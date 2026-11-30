import { drizzle } from "drizzle-orm/node-postgres";
import { fileURLToPath } from "node:url";
import pg from "pg";

import { readDatabaseConfig } from "../platform/config.ts";
import type { Db } from "./client.ts";
import { parseAdminIds, setupPreviewDatabase } from "./preview.ts";

/**
 * Build step of the Vercel preview deployments (vercel.json buildCommand:
 * `pnpm db:preview-setup && pnpm build`).
 *
 * The Neon integration gives each Git branch its own database branch
 * ("Create database branch for deployment") and injects its URLs into the
 * deployment. This migrates that branch, seeds it while empty, and makes the
 * characters of PREVIEW_ADMIN_IDS administrators (set in Vercel, Preview
 * environment): they sign in through dc-auth's `knx-dev` client.
 *
 * Skipped outside preview builds and without a Neon database: a production
 * build never touches a database.
 */
const log = (message: string) => console.log(`[preview-setup] ${message}`);

const dir = (path: string) => fileURLToPath(new URL(path, import.meta.url));

const neonUrl = process.env.DATABASE_URL_UNPOOLED;

if (process.env.VERCEL_ENV !== "preview") {
  log("skipped: not a preview build");
} else if (!neonUrl) {
  log("skipped: no Neon database (DATABASE_URL_UNPOOLED is not set)");
} else {
  const { url } = readDatabaseConfig({ DATABASE_URL: neonUrl });
  const client = new pg.Client({ connectionString: url, connectionTimeoutMillis: 10_000 });
  await client.connect();
  try {
    const report = await setupPreviewDatabase(
      {
        query: (text, params) => client.query(text, params as Array<unknown>),
        exec: (text) => client.query(text),
      },
      drizzle(client) as unknown as Db,
      {
        migrationsDir: dir("./migrations"),
        seedsDir: dir("./seeds"),
        adminIds: parseAdminIds(process.env.PREVIEW_ADMIN_IDS),
      },
    );
    log(
      report.applied.length > 0
        ? `migrations applied: ${report.applied.join(", ")}`
        : "database up to date",
    );
    log(report.seeds.length > 0 ? `seeded: ${report.seeds.join(", ")}` : "already seeded");
    log(`admins: ${report.admins.join(", ") || "none"}`);
  } finally {
    await client.end();
  }
}

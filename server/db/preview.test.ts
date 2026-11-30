import { afterEach, describe, expect, it } from "vite-plus/test";
import type { PGlite } from "@electric-sql/pglite";
import { drizzle } from "drizzle-orm/pglite";
import { fileURLToPath } from "node:url";

import type { Db } from "./client.ts";
import { parseAdminIds, setupPreviewDatabase } from "./preview.ts";
import { emptyPglite, MIGRATIONS_DIR } from "./testing/test-db.ts";

const SEEDS_DIR = fileURLToPath(new URL("./seeds", import.meta.url));

describe("preview database setup", { timeout: 120_000 }, () => {
  let client: PGlite | undefined;
  afterEach(async () => {
    await client?.close();
    client = undefined;
  });

  const setup = (pglite: PGlite, adminIds: Array<string>) =>
    setupPreviewDatabase(
      {
        query: (text, params) => pglite.query(text, params as Array<unknown>),
        exec: (text) => pglite.exec(text),
      },
      drizzle(pglite) as unknown as Db,
      { migrationsDir: MIGRATIONS_DIR, seedsDir: SEEDS_DIR, adminIds },
    );

  it("migrates and seeds a new branch, then leaves its data alone on later builds", async () => {
    client = await emptyPglite();
    const first = await setup(client, ["76113"]);
    expect(first.applied).toContain("0000_baseline");
    expect(first.seeds).toEqual(["001_sheet.sql"]);
    expect(first.admins).toEqual(["76113"]);

    await client.exec("UPDATE public.companies SET creation_override = '2001-01-01' WHERE id = 1");
    const second = await setup(client, ["76113"]);
    expect(second).toEqual({ applied: [], seeds: [], admins: ["76113"] });
    const { rows } = await client.query<{ creation_override: string }>(
      "SELECT creation_override::text FROM public.companies WHERE id = 1",
    );
    expect(rows[0]?.creation_override).toBe("2001-01-01");
    const admins = await client.query<{ count: number }>(
      "SELECT count(*)::int AS count FROM public.admins",
    );
    expect(admins.rows[0]?.count).toBe(1);
  });

  it("reads PREVIEW_ADMIN_IDS", () => {
    expect(parseAdminIds(undefined)).toEqual([]);
    expect(parseAdminIds("76113, 12345 54321")).toEqual(["76113", "12345", "54321"]);
  });
});

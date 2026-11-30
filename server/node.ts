import { serve } from "@hono/node-server";
import { serveStatic } from "@hono/node-server/serve-static";
import { Hono } from "hono";
import { readFile } from "node:fs/promises";
import { join } from "node:path";

import { createApp } from "./app.ts";
import { migrateDatabase } from "./db/pool.ts";
import { makeLiveDeps } from "./live.ts";
import { readDatabaseConfig } from "./platform/config.ts";

/**
 * Node server of the container (forge): the API under /api plus the built
 * front (dist/) with an SPA fallback. Locally, `pnpm dev:api` runs it on
 * port 3001 behind the Vite proxy; .env.local (`vercel env pull`) points it
 * at the Neon development database.
 */
const PORT = Number(process.env.PORT ?? 3000);
const STATIC_ROOT = process.env.STATIC_ROOT ?? "./dist";

// DB_MIGRATE=1 applies the pending migrations before serving: set in the
// Docker image, which runs on forge against forge-pg. `pnpm dev:api` and the
// Vercel function never migrate (previews do it while building).
if (process.env.DB_MIGRATE === "1") {
  const applied = await migrateDatabase(
    readDatabaseConfig().url,
    process.env.MIGRATIONS_DIR ?? "server/db/migrations",
  );
  console.log(
    applied.length > 0 ? `Migrations applied: ${applied.join(", ")}` : "Database up to date",
  );
}

const IMMUTABLE = "public, max-age=31536000, immutable";
const SHORT = "public, max-age=300, must-revalidate";
const REVALIDATE = "no-cache";

/** index.html of the build, read once; null when the front is not built. */
const indexHtml = await readFile(join(STATIC_ROOT, "index.html"), "utf8").catch(() => null);

const app = new Hono();

app.route("/", createApp(makeLiveDeps()));

app.use(
  "*",
  serveStatic({
    root: STATIC_ROOT,
    onFound: (_path, c) => {
      // Hashed file names under /assets never change; /data is refreshed
      // every few minutes; the rest revalidates.
      const path = c.req.path;
      c.header(
        "Cache-Control",
        path.startsWith("/assets/") ? IMMUTABLE : path.startsWith("/data/") ? SHORT : REVALIDATE,
      );
    },
  }),
);

/** Paths that must not fall back to index.html. */
const NO_FALLBACK = /^\/(api|assets|data)\//;

// SPA fallback: client-side routes get index.html. Unknown API paths and
// missing assets (an old chunk after a deploy) answer 404, not HTML.
app.get("*", (c) => {
  if (NO_FALLBACK.test(c.req.path) || indexHtml === null) {
    return c.notFound();
  }
  c.header("Cache-Control", REVALIDATE);
  return c.html(indexHtml);
});

const server = serve({ fetch: app.fetch, port: PORT }, ({ port }) => {
  console.log(`KNX listening on port ${port}`);
});

// Coolify stops the container with SIGTERM: finish the requests in flight.
const shutdown = () => {
  server.close(() => process.exit(0));
};
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);

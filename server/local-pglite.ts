import { serve } from "@hono/node-server";
import { Hono } from "hono";

import { createApp } from "./app.ts";
import { makeTestDb } from "./db/testing/test-db.ts";
import { grantAdmin } from "./admin/admin.commands.ts";
import { investorAccountOf, linkIdentity, loadUser } from "./feature/auth/auth.repo.postgres.ts";
import type { KnxUser } from "./feature/auth/auth.repo.postgres.ts";
import { makeModuleDeps } from "./feature/module/module.live.ts";

/**
 * The API without any database server, for local development and checks:
 * an in-memory Postgres (PGlite) migrated and seeded with the sheet's history,
 * lost when the process stops. `pnpm dev:api:local`, then `pnpm dev`.
 *
 * KNX_LOCAL_AS=<Dreadcast id> signs every request in as that character, made
 * an administrator: dc-auth is not reachable from here. Never in production:
 * this file is not part of the image nor of the Vercel function.
 */
const PORT = Number(process.env.PORT ?? 3001);
const testDb = await makeTestDb({ seed: true });
const { db } = testDb;

let signedIn: KnxUser | null = null;
const localAs = process.env.KNX_LOCAL_AS;
if (localAs) {
  await grantAdmin(db, localAs);
  const userId = await linkIdentity(db, {
    subject: `local-${localAs}`,
    dreadcastId: localAs,
    name: `Opérateur ${localAs}`,
  });
  signedIn = await loadUser(db, userId);
}

const app = createApp({
  db,
  auth: {
    routes: new Hono().all("/api/auth/:action{login|callback|logout|backchannel-logout}", (c) =>
      c.json({ error: "Connexion locale : lancez avec KNX_LOCAL_AS=<id Dreadcast>." }, 503),
    ),
    resolve: async () => signedIn,
  },
  investorAccountOf: (user) => investorAccountOf(db, user),
  module: makeModuleDeps(db, process.env),
  checkDatabase: async () => {},
});

serve({ fetch: app.fetch, port: PORT }, ({ port }) => {
  console.log(
    `KNX API (PGlite) listening on port ${port}${signedIn ? `, signed in as ${signedIn.dreadcastId}` : ""}`,
  );
});

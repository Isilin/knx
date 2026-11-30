import { sql } from "drizzle-orm";

import { withAnon } from "./db/client.ts";
import { makeNodeDb } from "./db/pool.ts";
import type { Deps } from "./deps.ts";
import { makeAuthGate } from "./feature/auth/auth.live.ts";
import { investorAccountOf } from "./feature/auth/auth.repo.postgres.ts";
import { makeModuleDeps } from "./feature/module/module.live.ts";
import { readAuthConfig, readDatabaseConfig } from "./platform/config.ts";

type Env = Readonly<Record<string, string | undefined>>;

/** Production services, configured from the environment. */
export const makeLiveDeps = (env: Env = process.env): Deps => {
  const { url, poolMax } = readDatabaseConfig(env);
  const { db, pool } = makeNodeDb(url, poolMax);

  return {
    db,
    auth: makeAuthGate(db, pool, readAuthConfig(env)),
    investorAccountOf: (user) => investorAccountOf(db, user),
    module: makeModuleDeps(db, env),
    checkDatabase: async () => {
      await withAnon(db, (tx) => tx.execute(sql`select 1 from public.companies limit 1`));
    },
  };
};

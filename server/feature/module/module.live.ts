import { sql } from "drizzle-orm";

import { jsonValue, toDbError, withAnon, type Db } from "../../db/client.ts";
import type { ApiDeps, RpcResult } from "./api.ts";
import { parseCorsOrigins } from "./config.ts";

type Env = Readonly<Record<string, string | undefined>>;

/**
 * The module's endpoints over Postgres. They run as a visitor (role anon):
 * ingest_snapshot and api_key_status check the module key themselves.
 */
export function makeModuleDeps(db: Db, env: Env): ApiDeps {
  return {
    corsOrigins: parseCorsOrigins(env.KNX_CORS_ORIGINS),
    now: () => new Date(),
    log: (message, detail) => console.error(`[knx-api] ${message}`, detail ?? ""),
    async rpc(fn, args): Promise<RpcResult> {
      try {
        const data = await withAnon(db, (tx) =>
          fn === "ingest_snapshot"
            ? jsonValue(
                tx,
                sql`public.ingest_snapshot(${args.p_key}, ${args.p_taken_on}::date, ${JSON.stringify(args.p_rows)}::jsonb)`,
              )
            : jsonValue(tx, sql`public.api_key_status(${args.p_key}, ${args.p_date}::date)`),
        );
        return { data, error: null };
      } catch (error) {
        const { message, code } = toDbError(error);
        return { data: null, error: code === undefined ? { message } : { message, code } };
      }
    },
  };
}

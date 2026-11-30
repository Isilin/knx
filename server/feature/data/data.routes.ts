import { Hono } from "hono";

import type { Db } from "../../db/client.ts";
import type { AuthMiddlewares } from "../../platform/auth.ts";
import { mountDataRoutes } from "./define.ts";
import { logoRoutes } from "./logos.ts";
import { readRoutes } from "./reads.ts";
import { rpcRoutes } from "./rpc.ts";
import { tableRoutes } from "./tables.ts";

/**
 * The data the front used to reach through Supabase (PostgREST, RPC,
 * Storage), now under /api: same rows, same SQL functions, same rules.
 */
export const dataRoutes = (db: Db, auth: AuthMiddlewares) =>
  new Hono()
    .route("/", logoRoutes(db, auth))
    .route("/", mountDataRoutes(db, auth, [...readRoutes, ...rpcRoutes, ...tableRoutes]));

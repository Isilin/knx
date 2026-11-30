import { Hono } from "hono";

import { handleReleves, handleStatus, type ApiDeps } from "./api.ts";

/**
 * The game module's API (contract: docs/api-module-jeu.md). Its handlers keep
 * their own Web Request -> Response form, CORS, method checks and
 * `{ ok, error: { code, message } }` bodies: the module depends on them as
 * they are, so they are mounted rather than rewritten as OpenAPI routes.
 */
export const moduleRoutes = (deps: ApiDeps) =>
  new Hono()
    .all("/v1/releves", (c) => handleReleves(c.req.raw, deps))
    .all("/v1/status", (c) => handleStatus(c.req.raw, deps));

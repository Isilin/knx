import { OpenAPIHono } from "@hono/zod-openapi";
import type { ContentfulStatusCode } from "hono/utils/http-status";

import { DbError } from "./db/client.ts";
import type { Deps } from "./deps.ts";
import { authRoutes } from "./feature/auth/auth.routes.ts";
import { dataRoutes } from "./feature/data/data.routes.ts";
import { moduleRoutes } from "./feature/module/module.routes.ts";
import { makeAuthMiddlewares } from "./platform/auth.ts";
import { healthRoutes } from "./platform/health.ts";
import { isHttpError } from "./platform/http-errors.ts";

/**
 * HTTP status of a database failure. The SQL functions raise their refusals
 * with a Postgres code and a message written for the operator: the message
 * travels as is, the code picks the status.
 */
const statusOfDbError = (code: string | undefined): ContentfulStatusCode => {
  switch (code) {
    case "42501": // insufficient_privilege: admins only, or someone else's data
      return 403;
    case "P0002": // no_data_found
      return 404;
    case "23505": // unique_violation
    case "23P01": // exclusion_violation
      return 409;
    case "22023": // invalid_parameter_value
    case "22P02": // invalid_text_representation
    case "23502": // not_null_violation
    case "23503": // foreign_key_violation
    case "23514": // check_violation
    case "P0001": // raise_exception without a code: a refusal of a SQL function
      return 400;
    default:
      return 500;
  }
};

/**
 * HTTP API under /api, over the given services (real ones in production,
 * fakes in tests).
 */
export const createApp = (deps: Deps) => {
  const auth = makeAuthMiddlewares(deps.auth.resolve);

  const api = new OpenAPIHono()
    .route("/", healthRoutes(deps.checkDatabase))
    .route("/", authRoutes(deps, auth))
    .route("/", dataRoutes(deps.db, auth))
    .route("/", moduleRoutes(deps.module));

  // dc-auth's routes carry their full paths (/api/auth/login, /callback,
  // /logout, /backchannel-logout).
  const app = new OpenAPIHono().route("/api", api).route("/", deps.auth.routes);

  app.doc31("/api/openapi.json", {
    openapi: "3.1.0",
    info: {
      title: "KNX API",
      version: "1",
      description:
        "API of KNX. The game module's endpoints (/api/v1/releves, /api/v1/status) are described in docs/api-module-jeu.md.",
    },
  });

  app.onError((error, c) => {
    if (isHttpError(error)) {
      return c.json(error.body, error.status);
    }
    if (error instanceof DbError) {
      const status = statusOfDbError(error.code);
      if (status === 500) {
        console.error("Database error:", error.code, error.message);
      }
      return c.json(
        error.code === undefined
          ? { error: error.message }
          : { error: error.message, code: error.code },
        status,
      );
    }
    console.error(error);
    return c.json({ error: "Erreur interne." }, 500);
  });

  return app;
};

/** Type of the API, for the typed client of the front (hono/client). */
export type AppType = ReturnType<typeof createApp>;

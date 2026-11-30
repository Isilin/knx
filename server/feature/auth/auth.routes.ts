import { createRoute, z } from "@hono/zod-openapi";

import type { AuthMiddlewares } from "../../platform/auth.ts";
import { noStore } from "../../platform/cache.ts";
import { featureRouter, jsonContent, middlewares } from "../../platform/router.ts";
import type { KnxUser } from "./auth.repo.postgres.ts";

const Me = z
  .object({
    user: z
      .object({
        dreadcastId: z.string(),
        name: z.string(),
        isAdmin: z.boolean(),
      })
      .nullable(),
    /** The investor_accounts row (every column, as PostgREST served it). */
    investor: z.record(z.string(), z.unknown()).nullable(),
  })
  .openapi("Me");

const meRoute = (auth: AuthMiddlewares) =>
  createRoute({
    method: "get",
    path: "/auth/me",
    tags: ["auth"],
    description: "The signed-in user and their investor account; user is null for visitors.",
    middleware: middlewares(noStore, auth.optionalUser),
    responses: { 200: jsonContent(Me, "Session") },
  });

export interface AuthRoutesDeps {
  readonly investorAccountOf: (user: KnxUser) => Promise<object | null>;
}

export const authRoutes = (deps: AuthRoutesDeps, auth: AuthMiddlewares) =>
  featureRouter().openapi(meRoute(auth), async (c) => {
    const user = c.var.maybeUser;
    if (!user) {
      return c.json({ user: null, investor: null }, 200);
    }
    const investor = (await deps.investorAccountOf(user)) as Record<string, unknown> | null;
    return c.json(
      {
        user: { dreadcastId: user.dreadcastId, name: user.name, isAdmin: user.isAdmin },
        investor,
      },
      200,
    );
  });

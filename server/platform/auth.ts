import type { Context, Hono } from "hono";
import { createMiddleware } from "hono/factory";

import type { KnxUser } from "../feature/auth/auth.repo.postgres.ts";
import { forbidden, unauthorized } from "./http-errors.ts";

/**
 * Sign-in as the routes see it: dc-auth's own routes (/api/auth/login,
 * /callback, /logout, /backchannel-logout) and the user of a request. A fake
 * in tests.
 */
export interface AuthGate {
  readonly routes: Hono;
  /** The user of the request's session cookie, or null. */
  readonly resolve: (c: Context) => Promise<KnxUser | null>;
}

export interface UserVariables {
  readonly user: KnxUser;
}

export interface MaybeUserVariables {
  /** null for visitors. */
  readonly maybeUser: KnxUser | null;
}

export const makeAuthMiddlewares = (resolve: AuthGate["resolve"]) => ({
  /** Visitors allowed: `maybeUser` is null without a live session. */
  optionalUser: createMiddleware<{ Variables: MaybeUserVariables }>(async (c, next) => {
    c.set("maybeUser", await resolve(c));
    await next();
  }),
  /** A live session: 401 otherwise. */
  requireUser: createMiddleware<{ Variables: UserVariables }>(async (c, next) => {
    const user = await resolve(c);
    if (!user) {
      throw unauthorized("Connexion requise.");
    }
    c.set("user", user);
    await next();
  }),
  /** An administrator's session: 401 for visitors, 403 for players. */
  requireAdmin: createMiddleware<{ Variables: UserVariables }>(async (c, next) => {
    const user = await resolve(c);
    if (!user) {
      throw unauthorized("Connexion requise.");
    }
    if (!user.isAdmin) {
      throw forbidden("Réservé aux administrateurs.");
    }
    c.set("user", user);
    await next();
  }),
});

export type AuthMiddlewares = ReturnType<typeof makeAuthMiddlewares>;

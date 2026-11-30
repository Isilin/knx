import { createDcAuth } from "@isilin/dc-auth-client";
import { pgSessionStore } from "@isilin/dc-auth-client/pg";
import { Hono } from "hono";
import type pg from "pg";

import type { Db } from "../../db/client.ts";
import type { AuthGate } from "../../platform/auth.ts";
import type { AuthConfig } from "../../platform/config.ts";
import { linkIdentity, loadUser, type KnxUser } from "./auth.repo.postgres.ts";

/** Answer of dc-auth's routes when this deployment has no dc-auth client. */
const unavailable = () =>
  new Hono().all("/api/auth/:action{login|callback|logout|backchannel-logout}", (c) =>
    c.json({ error: "Connexion indisponible : dc-auth n'est pas configuré ici." }, 503),
  );

/**
 * Sign-in through dc-auth (OIDC authorization code + PKCE, sessions in
 * private.session), or a gate that lets nobody in when `config` is null.
 */
export const makeAuthGate = (db: Db, pool: pg.Pool, config: AuthConfig | null): AuthGate => {
  if (!config) {
    return { routes: unavailable(), resolve: async () => null };
  }
  const dcAuth = createDcAuth<KnxUser>({
    issuer: config.issuer,
    clientId: config.clientId,
    clientSecret: config.clientSecret,
    secret: config.cookieSecret,
    ...(config.origin ? { origin: config.origin } : {}),
    sessions: pgSessionStore(pool, { table: "private.session" }),
    onLogin: (identity) => linkIdentity(db, identity),
    loadUser: (userId) => loadUser(db, userId),
  });
  return { routes: dcAuth.routes, resolve: dcAuth.resolve };
};

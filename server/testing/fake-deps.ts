import { Hono } from "hono";

import type { Db } from "../db/client.ts";
import type { Deps } from "../deps.ts";
import type { KnxUser } from "../feature/auth/auth.repo.postgres.ts";

export const ADMIN: KnxUser = {
  userId: "00000000-0000-0000-0000-000000000001",
  dreadcastId: "76113",
  name: "Pelagia",
  isAdmin: true,
};

export const PLAYER: KnxUser = {
  userId: "00000000-0000-0000-0000-000000000002",
  dreadcastId: "12345",
  name: "Joueur",
  isAdmin: false,
};

/** Services of route tests: nobody signed in and a silent module unless overridden. */
export const fakeDeps = (
  overrides: Partial<Deps> & { readonly signedIn?: KnxUser | null } = {},
): Deps => {
  const { signedIn = null, ...rest } = overrides;
  return {
    db: {} as Db,
    auth: { routes: new Hono(), resolve: async () => signedIn },
    investorAccountOf: async () => null,
    module: {
      corsOrigins: "*",
      now: () => new Date("2026-11-30T12:00:00Z"),
      log: () => {},
      rpc: async () => ({ data: { outcome: "unauthorized" }, error: null }),
    },
    checkDatabase: async () => {},
    ...rest,
  };
};

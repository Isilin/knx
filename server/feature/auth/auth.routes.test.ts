import { describe, expect, it } from "vite-plus/test";
import { Hono } from "hono";

import { createApp } from "../../app.ts";
import { makeAuthMiddlewares } from "../../platform/auth.ts";
import { ADMIN, PLAYER, fakeDeps } from "../../testing/fake-deps.ts";
import { makeAuthGate } from "./auth.live.ts";

describe("GET /api/auth/me", () => {
  it("tells visitors they are not signed in", async () => {
    const response = await createApp(fakeDeps()).request("/api/auth/me");
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ user: null, investor: null });
    expect(response.headers.get("Cache-Control")).toContain("no-store");
  });

  it("gives the signed-in user and their investor account", async () => {
    const app = createApp(
      fakeDeps({
        signedIn: ADMIN,
        investorAccountOf: async (user) => ({ user_id: user.userId, login: user.dreadcastId }),
      }),
    );
    const response = await app.request("/api/auth/me");
    expect(await response.json()).toEqual({
      user: { dreadcastId: "76113", name: "Pelagia", isAdmin: true },
      investor: { user_id: ADMIN.userId, login: "76113" },
    });
  });
});

describe("a deployment without a dc-auth client", () => {
  it("answers 503 on the sign-in routes and lets nobody in", async () => {
    const gate = makeAuthGate({} as never, {} as never, null);
    const app = createApp(fakeDeps({ auth: gate }));
    const login = await app.request("/api/auth/login");
    expect(login.status).toBe(503);
    expect(await login.json()).toMatchObject({ error: expect.stringContaining("dc-auth") });
    expect(await (await app.request("/api/auth/me")).json()).toEqual({
      user: null,
      investor: null,
    });
  });
});

describe("auth middlewares", () => {
  const appWith = (user: typeof ADMIN | null) => {
    const auth = makeAuthMiddlewares(async () => user);
    const app = new Hono()
      .get("/user", auth.requireUser, (c) => c.text(c.var.user.dreadcastId))
      .get("/admin", auth.requireAdmin, (c) => c.text(c.var.user.dreadcastId));
    app.onError((error, c) =>
      c.json({ error: error.message }, (error as { status?: 401 | 403 }).status ?? 500),
    );
    return app;
  };

  it("requireUser: 401 for visitors", async () => {
    expect((await appWith(null).request("/user")).status).toBe(401);
    expect(await (await appWith(PLAYER).request("/user")).text()).toBe("12345");
  });

  it("requireAdmin: 401 for visitors, 403 for players", async () => {
    expect((await appWith(null).request("/admin")).status).toBe(401);
    expect((await appWith(PLAYER).request("/admin")).status).toBe(403);
    expect(await (await appWith(ADMIN).request("/admin")).text()).toBe("76113");
  });
});

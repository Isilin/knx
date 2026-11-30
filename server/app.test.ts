import { describe, expect, it } from "vite-plus/test";

import { createApp } from "./app.ts";
import type { Deps } from "./deps.ts";
import { toApiRequest } from "./vercel.ts";

const fakeDeps = (overrides: Partial<Deps> = {}): Deps => ({
  module: {
    corsOrigins: "*",
    now: () => new Date("2026-11-30T12:00:00Z"),
    log: () => {},
    rpc: async () => ({ data: { outcome: "unauthorized" }, error: null }),
  },
  checkDatabase: async () => {},
  ...overrides,
});

describe("app", () => {
  it("answers the healthcheck while the database answers", async () => {
    const response = await createApp(fakeDeps()).request("/api/health");
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ status: "ok" });
    expect(response.headers.get("Cache-Control")).toContain("no-store");
  });

  it("answers 503 when the database is unreachable", async () => {
    const app = createApp(
      fakeDeps({
        checkDatabase: async () => {
          throw new Error("connection refused");
        },
      }),
    );
    const response = await app.request("/api/health");
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ status: "error" });
  });

  it("mounts the game module's endpoints with their own contract", async () => {
    const app = createApp(fakeDeps());
    const preflight = await app.request("/api/v1/releves", { method: "OPTIONS" });
    expect(preflight.status).toBe(204);
    expect(preflight.headers.get("Access-Control-Allow-Origin")).toBe("*");

    const noKey = await app.request("/api/v1/status");
    expect(noKey.status).toBe(401);
    expect(await noKey.json()).toMatchObject({ ok: false, error: { code: "cle_absente" } });
  });

  it("serves its OpenAPI description", async () => {
    const response = await createApp(fakeDeps()).request("/api/openapi.json");
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ openapi: "3.1.0", paths: { "/api/health": {} } });
  });
});

describe("toApiRequest", () => {
  it("rebuilds the path a vercel.json rewrite moved into ?__path=", () => {
    const request = toApiRequest(
      new Request("https://knx.example/api/server?__path=v1/status&date=2026-11-30"),
    );
    expect(new URL(request.url).pathname).toBe("/api/v1/status");
    expect(new URL(request.url).search).toBe("?date=2026-11-30");
  });

  it("leaves other requests alone", () => {
    const request = new Request("https://knx.example/api/health");
    expect(toApiRequest(request)).toBe(request);
  });
});

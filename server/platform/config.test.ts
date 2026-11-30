import { describe, expect, it } from "vite-plus/test";

import { readDatabaseConfig } from "./config.ts";

describe("readDatabaseConfig", () => {
  it("reads DATABASE_URL and the pool size", () => {
    expect(
      readDatabaseConfig({
        DATABASE_URL: "postgres://knx:secret@db:5432/knx",
        DATABASE_POOL_MAX: "4",
      }),
    ).toEqual({ url: "postgres://knx:secret@db:5432/knx", poolMax: 4 });
  });

  it("requires a postgres:// URL, without echoing the password", () => {
    expect(() => readDatabaseConfig({})).toThrow("Missing environment variable DATABASE_URL");
    expect(() =>
      readDatabaseConfig({ DATABASE_URL: "https://user:secret@project.supabase.co" }),
    ).toThrow(/must be a postgres:\/\/ URL, got https:\/\/project\.supabase\.co$/);
  });

  it("gives sslmode=require its libpq meaning", () => {
    const { url } = readDatabaseConfig({
      DATABASE_URL: "postgres://u:p@neon.tech/db?sslmode=require",
    });
    expect(new URL(url).searchParams.get("uselibpqcompat")).toBe("true");
  });

  it("refuses a pool size that is not a positive integer", () => {
    expect(() =>
      readDatabaseConfig({ DATABASE_URL: "postgres://u:p@db/knx", DATABASE_POOL_MAX: "0" }),
    ).toThrow("DATABASE_POOL_MAX");
  });
});

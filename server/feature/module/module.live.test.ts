import { afterEach, beforeEach, describe, expect, it } from "vite-plus/test";
import { sql } from "drizzle-orm";

import { todayIn } from "../../../src/domain/dates.ts";
import { createApp } from "../../app.ts";
import { jsonValue, withUser } from "../../db/client.ts";
import { createAdmin, makeTestDb, type TestDb } from "../../db/testing/test-db.ts";
import { fakeDeps } from "../../testing/fake-deps.ts";
import { GAME_TIME_ZONE } from "./api.ts";
import { makeModuleDeps } from "./module.live.ts";

/** The whole path of a report: HTTP, the handlers, Postgres and its functions. */
describe("game module over Postgres", { timeout: 60_000 }, () => {
  let testDb: TestDb;
  beforeEach(async () => {
    testDb = await makeTestDb();
  }, 60_000);
  afterEach(async () => {
    await testDb.close();
  });

  const app = () => createApp(fakeDeps({ module: makeModuleDeps(testDb.db, {}) }));

  const newKey = async () => {
    const adminId = await createAdmin(testDb);
    const { secret } = await withUser(testDb.db, { userId: adminId }, (tx) =>
      jsonValue<{ secret: string }>(tx, sql`public.create_api_key('module de test')`),
    );
    return secret;
  };

  it("receives a report, keeps it pending, and tells where it stands", async () => {
    const key = await newKey();
    const date = todayIn(GAME_TIME_ZONE, new Date());

    const sent = await app().request("/api/v1/releves", {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        date,
        rows: [
          {
            name: "Armacham Technology",
            rank: 1,
            chiffre: 677085,
            capital: 27120847,
            employees: 4,
          },
          { name: "Seven", rank: 2, chiffre: 4700 },
        ],
      }),
    });
    expect(sent.status).toBe(201);
    expect(await sent.json()).toMatchObject({
      ok: true,
      status: "pending",
      outcome: "created",
      rows: 2,
    });

    const status = await app().request(`/api/v1/status?date=${date}`, {
      headers: { Authorization: `Bearer ${key}` },
    });
    expect(status.status).toBe(200);
    expect(await status.json()).toMatchObject({
      ok: true,
      key: { name: "module de test" },
      date,
      state: "pending",
    });
  });

  it("refuses an unknown key", async () => {
    const response = await app().request("/api/v1/status", {
      headers: { Authorization: `Bearer knx_${"0".repeat(64)}` },
    });
    expect(response.status).toBe(401);
    expect(await response.json()).toMatchObject({ ok: false, error: { code: "cle_invalide" } });
  });
});

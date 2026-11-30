import { afterEach, beforeEach, describe, expect, it } from "vite-plus/test";
import { sql } from "drizzle-orm";

import { DbError, jsonRows, jsonValue, withAnon, withUser } from "./client.ts";
import { createAdmin, createUser, makeTestDb, type TestDb } from "./testing/test-db.ts";

const ROWS = [
  { name: "Kessler Industries", rank: 1, chiffre: 120000, capital: 50000, employees: 12 },
  { name: "Nomura Holdings", rank: 2, chiffre: 90000, capital: null, employees: 8 },
];

/** The date the SQL functions consider "today" (Europe/Paris). */
const today = sql`(now() at time zone 'Europe/Paris')::date`;

// PGlite start-up and the first migration take seconds.
describe("database layer", { timeout: 60_000 }, () => {
  let testDb: TestDb;
  beforeEach(async () => {
    testDb = await makeTestDb();
  }, 60_000);
  afterEach(async () => {
    await testDb.close();
  });

  describe("claims", () => {
    it("a visitor has no uid and is not an admin", async () => {
      const result = await withAnon(testDb.db, (tx) =>
        jsonValue(tx, sql`json_build_object('uid', auth.uid(), 'admin', public.is_admin())`),
      );
      expect(result).toEqual({ uid: null, admin: false });
    });

    it("a signed-in user is seen through auth.uid(), admins through the admins table", async () => {
      const adminId = await createAdmin(testDb);
      const playerId = await createUser(testDb, "12345");
      const asAdmin = await withUser(testDb.db, { userId: adminId }, (tx) =>
        jsonValue(tx, sql`json_build_object('uid', auth.uid(), 'admin', public.is_admin())`),
      );
      const asPlayer = await withUser(testDb.db, { userId: playerId }, (tx) =>
        jsonValue(tx, sql`public.is_admin()`),
      );
      expect(asAdmin).toEqual({ uid: adminId, admin: true });
      expect(asPlayer).toBe(false);
    });
  });

  describe("row level security", () => {
    it("visitors only read published snapshots", async () => {
      await testDb.admin.exec(`
        INSERT INTO public.snapshots (taken_on, source, status) VALUES ('2026-11-01', 'sheet', 'published');
        INSERT INTO public.snapshots (taken_on, source, status, pending_rows)
          VALUES ('2026-11-02', 'userscript', 'pending', '[]'::jsonb);
      `);
      const visible = await withAnon(testDb.db, (tx) =>
        jsonRows<{ taken_on: string }>(
          tx,
          sql`select taken_on from public.snapshots order by taken_on`,
        ),
      );
      expect(visible).toEqual([{ taken_on: "2026-11-01" }]);
    });

    it("the session table is out of reach of the API roles", async () => {
      const userId = await createUser(testDb, "12345");
      await expect(
        withUser(testDb.db, { userId }, (tx) => jsonRows(tx, sql`select * from private.session`)),
      ).rejects.toBeInstanceOf(DbError);
    });
  });

  describe("JSON built by Postgres", () => {
    it("has the PostgREST forms: bigint as number, timestamptz in ISO with offset", async () => {
      await testDb.admin.exec(
        "INSERT INTO public.snapshots (taken_on, source, status) VALUES ('2026-11-01', 'sheet', 'published')",
      );
      const [snapshot] = await withAnon(testDb.db, (tx) =>
        jsonRows<{ id: unknown; created_at: string }>(
          tx,
          sql`select id, created_at from public.snapshots`,
        ),
      );
      expect(typeof snapshot?.id).toBe("number");
      expect(snapshot?.created_at).toMatch(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?\+00:00$/);
    });

    it("keeps the module keys out of reach of the API roles (functions only)", async () => {
      const userId = await createAdmin(testDb);
      await expect(
        withUser(testDb.db, { userId }, (tx) => jsonRows(tx, sql`select * from public.api_keys`)),
      ).rejects.toMatchObject({ code: "42501" });
    });
  });

  describe("game module", () => {
    it("an admin creates a key, the module sends a report with it, it waits for review", async () => {
      const adminId = await createAdmin(testDb);
      const created = await withUser(testDb.db, { userId: adminId }, (tx) =>
        jsonValue<{ secret: string }>(tx, sql`public.create_api_key('module')`),
      );
      expect(created.secret).toMatch(/^knx_[0-9a-f]{64}$/);

      const outcome = await withAnon(testDb.db, (tx) =>
        jsonValue<{ outcome: string }>(
          tx,
          sql`public.ingest_snapshot(${created.secret}, ${today}, ${JSON.stringify(ROWS)}::jsonb)`,
        ),
      );
      expect(outcome.outcome).toBe("created");

      const pending = await withUser(testDb.db, { userId: adminId }, (tx) =>
        jsonValue<Array<unknown>>(tx, sql`public.pending_snapshots()`),
      );
      expect(pending).toHaveLength(1);
    });

    it("an unknown key is refused, and only admins create keys", async () => {
      const outcome = await withAnon(testDb.db, (tx) =>
        jsonValue<{ outcome: string }>(
          tx,
          sql`public.ingest_snapshot(${`knx_${"0".repeat(64)}`}, ${today}, ${JSON.stringify(ROWS)}::jsonb)`,
        ),
      );
      expect(outcome.outcome).toBe("unauthorized");

      const playerId = await createUser(testDb, "12345");
      await expect(
        withUser(testDb.db, { userId: playerId }, (tx) =>
          jsonValue(tx, sql`public.create_api_key('x')`),
        ),
      ).rejects.toMatchObject({ code: "42501" });
    });
  });

  describe("logos", () => {
    const webp = Buffer.from("RIFF0000WEBPVP8 fake image bytes");

    it("an admin sets a logo: stored with its hash, profile address updated, public to read", async () => {
      const adminId = await createAdmin(testDb);
      const { rows } = await testDb.admin.query<{ id: number }>(
        "INSERT INTO public.company_profiles DEFAULT VALUES RETURNING id",
      );
      const profileId = rows[0]?.id;

      const url = await withUser(testDb.db, { userId: adminId }, (tx) =>
        jsonValue<string>(tx, sql`public.set_company_logo(${profileId}, ${webp}, 'image/webp')`),
      );
      expect(url).toMatch(new RegExp(`^/api/logos/${profileId}/[0-9a-f]{64}$`));

      const [read] = await withAnon(testDb.db, (tx) =>
        jsonRows<{ logo_url: string; content_type: string }>(
          tx,
          sql`select p.logo_url, l.content_type
              from public.company_profiles p join public.company_logos l on l.profile_id = p.id`,
        ),
      );
      expect(read).toEqual({ logo_url: url, content_type: "image/webp" });

      await withUser(testDb.db, { userId: adminId }, (tx) =>
        jsonValue(tx, sql`public.clear_company_logo(${profileId})`),
      );
      const left = await withAnon(testDb.db, (tx) =>
        jsonRows(tx, sql`select * from public.company_logos`),
      );
      expect(left).toEqual([]);
    });

    it("players cannot change logos", async () => {
      const playerId = await createUser(testDb, "12345");
      await expect(
        withUser(testDb.db, { userId: playerId }, (tx) =>
          jsonValue(tx, sql`public.set_company_logo(1, ${webp}, 'image/webp')`),
        ),
      ).rejects.toMatchObject({ code: "42501" });
    });
  });
});

describe("seeded database", { timeout: 60_000 }, () => {
  it("serves the market dataset to visitors", async () => {
    const testDb = await makeTestDb({ seed: true });
    try {
      const dataset = await withAnon(testDb.db, (tx) =>
        jsonValue<{ companies: Array<unknown> }>(tx, sql`public.market_dataset()`),
      );
      expect(dataset.companies.length).toBeGreaterThan(0);
    } finally {
      await testDb.close();
    }
  });
});

import { afterAll, beforeAll, describe, expect, it } from "vite-plus/test";

import { createApp } from "../../app.ts";
import { createAdmin, makeTestDb, type TestDb } from "../../db/testing/test-db.ts";
import { fakeDeps } from "../../testing/fake-deps.ts";
import { linkIdentity, loadUser, type KnxUser } from "../auth/auth.repo.postgres.ts";
import { readRoutes } from "./reads.ts";
import { rpcRoutes } from "./rpc.ts";

/**
 * The data routes over the real schema (seeded from the sheet), as a visitor,
 * a player and the administrator.
 */
describe("data routes", { timeout: 120_000 }, () => {
  let testDb: TestDb;
  let admin: KnxUser;
  let player: KnxUser;
  let companyId: number;
  let profileId: number;

  beforeAll(async () => {
    testDb = await makeTestDb({ seed: true });
    const adminId = await createAdmin(testDb);
    admin = { userId: adminId, dreadcastId: "76113", name: "Pelagia", isAdmin: true };
    const playerId = await linkIdentity(testDb.db, {
      subject: "sub-player",
      dreadcastId: "12345",
      name: "Joueur",
    });
    player = (await loadUser(testDb.db, playerId))!;
    const { rows } = await testDb.admin.query<{ id: number; profile_id: number }>(
      "SELECT id, profile_id FROM public.companies WHERE profile_id IS NOT NULL ORDER BY id LIMIT 1",
    );
    companyId = rows[0]!.id;
    profileId = rows[0]!.profile_id;
  }, 120_000);
  afterAll(async () => {
    await testDb.close();
  });

  const as = (user: KnxUser | null) => createApp(fakeDeps({ db: testDb.db, signedIn: user }));
  const send = (user: KnxUser | null, method: string, path: string, body?: unknown) =>
    as(user).request(`/api${path}`, {
      method,
      headers: body === undefined ? {} : { "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    });

  describe("reads", () => {
    it("every read answers visitors (row level security filters what they see)", async () => {
      for (const { path } of readRoutes) {
        const response = await send(null, "GET", path);
        // pending_snapshots and list_api_keys refuse anyone but an admin.
        const expected = path === "/reports/pending" || path === "/api-keys" ? 403 : 200;
        expect(response.status, path).toBe(expected);
      }
    });

    it("load gives the dataset and the price settings", async () => {
      const body = (await (await send(null, "GET", "/load")).json()) as {
        dataset: { companies: Array<unknown> };
        valuationSettings: Array<unknown>;
      };
      expect(body.dataset.companies.length).toBeGreaterThan(0);
      expect(Array.isArray(body.valuationSettings)).toBe(true);
    });

    it("a player sees their own account, the admin every account", async () => {
      const mine = (await (await send(player, "GET", "/accounts")).json()) as Array<{
        login: string;
      }>;
      expect(mine.map((a) => a.login)).toEqual(["12345"]);
      const all = (await (await send(admin, "GET", "/accounts")).json()) as Array<unknown>;
      expect(all.length).toBe(1);
    });
  });

  describe("reference tables (administrators)", () => {
    it("visitors and players are turned away", async () => {
      const draft = { name: "Consortium refusé", color: "bleu" };
      expect((await send(null, "POST", "/consortiums", draft)).status).toBe(401);
      expect((await send(player, "POST", "/consortiums", draft)).status).toBe(403);
    });

    it("consortiums: create, rename, duplicate refused with its code, delete", async () => {
      expect(
        (await send(admin, "POST", "/consortiums", { name: " Zaibatsu ", color: "magenta" }))
          .status,
      ).toBe(204);
      const { rows } = await testDb.admin.query<{ id: number; name: string }>(
        "SELECT id, name FROM public.consortiums WHERE name = 'Zaibatsu'",
      );
      const created = rows[0]!;
      expect(
        (
          await send(admin, "PUT", `/consortiums/${created.id}`, {
            name: "Zaibatsu 2",
            color: "magenta",
          })
        ).status,
      ).toBe(204);
      await send(admin, "POST", "/consortiums", { name: "Doublon", color: "bleu" });
      const duplicate = await send(admin, "POST", "/consortiums", {
        name: "Doublon",
        color: "bleu",
      });
      expect(duplicate.status).toBe(409);
      expect(await duplicate.json()).toMatchObject({ code: "23505" });
      expect((await send(admin, "DELETE", `/consortiums/${created.id}`)).status).toBe(204);
      expect((await send(admin, "DELETE", `/consortiums/${created.id}`)).status).toBe(404);
    });

    it("writes json columns, arrays and partial updates", async () => {
      const ok = async (method: string, path: string, body?: unknown) => {
        const response = await send(admin, method, path, body);
        expect(response.status, `${method} ${path}: ${await response.clone().text()}`).toBe(204);
      };
      await ok("POST", "/company-events", {
        companyId: String(companyId),
        date: "2026-11-01",
        kind: "renamed",
        details: { from: "Ancien nom" },
        note: null,
      });
      await ok("POST", "/market-events", {
        date: "2026-11-02",
        label: "Krach",
        title: "Krach boursier",
        description: null,
        span: 3,
      });
      await ok("POST", "/valuation-settings", {
        date: "2026-11-03",
        method: "v1",
        params: { premium: 0.1 },
        note: "test",
      });
      await ok("POST", "/security-operations", {
        companyId: String(companyId),
        date: "2026-11-04",
        kind: "split",
        shares: null,
        ratio: 2,
        note: null,
      });
      await ok("POST", "/balance-sheets", {
        companyId: String(companyId),
        date: "2026-11-05",
        land: 1000,
        building: 2000,
        fittings: null,
        stock: 50,
        source: "audited",
        note: null,
      });
      await ok("POST", "/wage-figures", {
        companyId: String(companyId),
        date: "2026-11-06",
        wage: 300,
        source: "audited",
        note: null,
      });
      await ok("POST", "/dividend-policies", {
        companyId: String(companyId),
        decidedOn: "2026-11-07",
        policy: "none",
        note: "  ",
      });
      await ok("PATCH", `/profiles/${profileId}`, { hidden: true });
      await ok("PATCH", `/companies/${companyId}`, { creationOverride: "2026-01-01" });
      await ok("PUT", `/accounts/${player.userId}/insiders`, { profileIds: [String(profileId)] });

      const { rows } = await testDb.admin.query<{ insider_of: Array<number>; hidden: boolean }>(
        `SELECT a.insider_of, p.hidden FROM public.investor_accounts a, public.company_profiles p
         WHERE a.user_id = $1 AND p.id = $2`,
        [player.userId, profileId],
      );
      expect(rows[0]).toEqual({ insider_of: [profileId], hidden: true });
    });

    it("refuses a malformed body with a 400", async () => {
      const response = await send(admin, "POST", "/wage-figures", { companyId: "x", date: "hier" });
      expect(response.status).toBe(400);
      expect(await response.json()).toMatchObject({ code: "INVALID_PAYLOAD" });
    });
  });

  describe("SQL functions", () => {
    /** A well-formed body for each function route: business refusals are fine, 500s are not. */
    const bodies: Record<string, unknown> = {
      "/reports/publish": {
        date: "2026-11-20",
        source: "form",
        rows: [],
        closures: [],
        replace: false,
      },
      "/reports/withdraw": { date: "1999-01-01" },
      "/reports/pending/:id/publish": { rows: [], closures: [] },
      "/profiles/:id/memberships": { periods: [] },
      "/cash/withdrawals": { amount: 100, note: null },
      "/cash/deposits": {
        accountId: "00000000-0000-0000-0000-000000000002",
        amount: 100,
        note: null,
      },
      "/market/orders": { companyId: "1", side: "buy", quantity: 1, limit: 10, sessions: 1 },
      "/market/ranking/visibility": { value: true },
      "/market/sessions": { date: "2026-11-20" },
      "/market/sessions/:id/close": { reportDate: "2026-11-20", references: [], params: {} },
      "/market/offers": { companyId: "1", kind: "sale", shares: 10, price: 5, note: null },
      "/market/offers/:id/subscribe": { quantity: 1 },
      "/dividends": { companyId: "1", perShare: 1, note: null },
      "/dividends/:id/cancel": { reason: null },
      "/accounts/:id/freeze": { reason: "succession", note: null },
      "/accounts/:id/unfreeze": { outcome: null },
      "/accounts/:id/close": { outcome: null },
      "/accounts/transfers": {
        fromAccount: "00000000-0000-0000-0000-000000000002",
        toAccount: "00000000-0000-0000-0000-000000000003",
        companyId: null,
        quantity: null,
        amount: 10,
        reason: "succession",
        note: null,
      },
      "/accounts/:id/sell": { companyId: "1", quantity: 1, limit: 10, sessions: 1 },
      "/accounts/:id/buyback": { companyId: "1", quantity: 1, price: 10 },
      "/api-keys": { name: "clé" },
    };
    const pathOf = (template: string) =>
      template
        .replace("/accounts/:id/", `/accounts/${"00000000-0000-0000-0000-000000000002"}/`)
        .replace("/profiles/:id/", `/profiles/999999/`)
        .replace(":id", "999999");

    for (const definition of rpcRoutes) {
      it(`${definition.method.toUpperCase()} ${definition.path} reaches its function`, async () => {
        for (const user of [player, admin]) {
          const response = await send(
            user,
            definition.method,
            pathOf(definition.path),
            definition.body ? bodies[definition.path] : undefined,
          );
          const text = await response.text();
          expect(response.status, `${user.dreadcastId}: ${text}`).not.toBe(500);
          expect(text).not.toMatch(/does not exist|n'existe pas/);
        }
      });
    }

    it("module keys: the admin creates one (shown once), lists it, revokes it", async () => {
      const created = (await (
        await send(admin, "POST", "/api-keys", { name: "module" })
      ).json()) as {
        secret: string;
        key: { id: number };
      };
      expect(created.secret).toMatch(/^knx_[0-9a-f]{64}$/);
      const listed = (await (await send(admin, "GET", "/api-keys")).json()) as Array<{
        id: number;
      }>;
      expect(listed.map((k) => k.id)).toContain(created.key.id);
      expect((await send(admin, "POST", `/api-keys/${created.key.id}/revoke`)).status).toBe(204);
      expect((await send(player, "POST", "/api-keys", { name: "x" })).status).toBe(403);
    });

    it("the session the admin opened is public, and only one is open at a time", async () => {
      // The loop above opened one as the admin: a second one is refused.
      const second = await send(admin, "POST", "/market/sessions", { date: "2026-11-21" });
      expect(second.status).toBe(400);
      expect(((await second.json()) as { error: string }).error.length).toBeGreaterThan(0);
      const sessions = (await (await send(null, "GET", "/market/sessions")).json()) as Array<{
        status: string;
      }>;
      expect(sessions.some((s) => s.status === "open")).toBe(true);
    });
  });

  describe("logos", () => {
    const image = new Uint8Array([82, 73, 70, 70, 1, 2, 3, 4, 87, 69, 66, 80]);
    const put = (user: KnxUser | null, type = "image/webp") =>
      as(user).request(`/api/profiles/${profileId}/logo`, {
        method: "PUT",
        headers: { "Content-Type": type },
        body: image,
      });

    it("the admin uploads a logo, served forever at its hashed address", async () => {
      const response = await put(admin);
      expect(response.status).toBe(200);
      const { logoUrl } = (await response.json()) as { logoUrl: string };
      expect(logoUrl).toMatch(new RegExp(`^/api/logos/${profileId}/[0-9a-f]{64}$`));

      const served = await as(null).request(logoUrl);
      expect(served.status).toBe(200);
      expect(served.headers.get("Content-Type")).toBe("image/webp");
      expect(served.headers.get("Cache-Control")).toContain("immutable");
      expect(new Uint8Array(await served.arrayBuffer())).toEqual(image);

      expect((await as(null).request(`/api/logos/${profileId}/${"0".repeat(64)}`)).status).toBe(
        404,
      );
      expect((await send(admin, "DELETE", `/profiles/${profileId}/logo`)).status).toBe(204);
      expect((await as(null).request(logoUrl)).status).toBe(404);
    });

    it("refuses players and other formats", async () => {
      expect((await put(player)).status).toBe(403);
      expect((await put(admin, "image/gif")).status).toBe(400);
    });
  });
});

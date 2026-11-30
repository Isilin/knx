import { afterEach, beforeEach, describe, expect, it } from "vite-plus/test";

import { grantAdmin } from "../../admin/admin.commands.ts";
import { makeTestDb, type TestDb } from "../../db/testing/test-db.ts";
import { investorAccountOf, linkIdentity, loadUser } from "./auth.repo.postgres.ts";

const pelagia = { subject: "sub-pelagia", dreadcastId: "76113", name: "Pelagia" };
const player = { subject: "sub-player", dreadcastId: "12345", name: "Joueur" };

describe("dc-auth identities", { timeout: 60_000 }, () => {
  let testDb: TestDb;
  beforeEach(async () => {
    testDb = await makeTestDb();
  }, 60_000);
  afterEach(async () => {
    await testDb.close();
  });

  const accounts = () =>
    testDb.admin.query<{ dreadcast_id: string; subject: string | null; name: string | null }>(
      "SELECT dreadcast_id, subject, name FROM auth.users ORDER BY dreadcast_id",
    );

  it("a first sign-in creates the account, as an investor named after the character", async () => {
    const id = await linkIdentity(testDb.db, player);
    expect((await accounts()).rows).toEqual([
      { dreadcast_id: "12345", subject: "sub-player", name: "Joueur" },
    ]);
    expect(await loadUser(testDb.db, id)).toEqual({
      userId: id,
      dreadcastId: "12345",
      name: "Joueur",
      isAdmin: false,
    });
    const user = await loadUser(testDb.db, id);
    expect(await investorAccountOf(testDb.db, user!)).toMatchObject({
      user_id: id,
      login: "12345",
      display_name: "Joueur",
      must_change_password: false,
      closed_at: null,
    });
  });

  it("later sign-ins find the same account and follow the character's name", async () => {
    const id = await linkIdentity(testDb.db, player);
    expect(await linkIdentity(testDb.db, { ...player, name: "Joueur renommé" })).toBe(id);
    expect((await accounts()).rows).toHaveLength(1);
    const user = await loadUser(testDb.db, id);
    expect(user?.name).toBe("Joueur renommé");
    expect(await investorAccountOf(testDb.db, user!)).toMatchObject({
      display_name: "Joueur renommé",
    });
  });

  it("the first sign-in of an admin granted ahead takes the prepared account", async () => {
    await grantAdmin(testDb.db, "76113");
    const id = await linkIdentity(testDb.db, pelagia);
    expect((await accounts()).rows).toEqual([
      { dreadcast_id: "76113", subject: "sub-pelagia", name: "Pelagia" },
    ]);
    expect((await loadUser(testDb.db, id))?.isAdmin).toBe(true);
  });

  it("an account dc-auth re-created for the same character takes it over", async () => {
    const id = await linkIdentity(testDb.db, player);
    expect(await linkIdentity(testDb.db, { ...player, subject: "sub-player-2" })).toBe(id);
    expect((await accounts()).rows).toEqual([
      { dreadcast_id: "12345", subject: "sub-player-2", name: "Joueur" },
    ]);
  });

  it("an unknown or deleted account has no session", async () => {
    expect(await loadUser(testDb.db, "00000000-0000-0000-0000-000000000000")).toBeNull();
  });

  it("a player only reads their own investor account", async () => {
    const playerId = await linkIdentity(testDb.db, player);
    await linkIdentity(testDb.db, pelagia);
    const user = await loadUser(testDb.db, playerId);
    expect(await investorAccountOf(testDb.db, user!)).toMatchObject({ login: "12345" });
  });
});

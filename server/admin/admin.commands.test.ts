import { afterEach, beforeEach, describe, expect, it } from "vite-plus/test";

import { makeTestDb, type TestDb } from "../db/testing/test-db.ts";
import { linkIdentity } from "../feature/auth/auth.repo.postgres.ts";
import { grantAdmin, listAdmins, revokeAdmin } from "./admin.commands.ts";

describe("admin CLI", { timeout: 60_000 }, () => {
  let testDb: TestDb;
  beforeEach(async () => {
    testDb = await makeTestDb();
  }, 60_000);
  afterEach(async () => {
    await testDb.close();
  });

  it("grants a character that never signed in, then shows it once signed in", async () => {
    expect(await grantAdmin(testDb.db, "76113")).toBe("granted");
    expect(await listAdmins(testDb.db)).toEqual([
      { dreadcastId: "76113", name: null, signedIn: false },
    ]);
    await linkIdentity(testDb.db, { subject: "sub", dreadcastId: "76113", name: "Pelagia" });
    expect(await listAdmins(testDb.db)).toEqual([
      { dreadcastId: "76113", name: "Pelagia", signedIn: true },
    ]);
  });

  it("grants an existing account, once", async () => {
    await linkIdentity(testDb.db, { subject: "sub", dreadcastId: "12345", name: "Joueur" });
    expect(await grantAdmin(testDb.db, "12345")).toBe("granted");
    expect(await grantAdmin(testDb.db, "12345")).toBe("already");
    expect(await listAdmins(testDb.db)).toHaveLength(1);
  });

  it("revokes", async () => {
    await grantAdmin(testDb.db, "76113");
    expect(await revokeAdmin(testDb.db, "76113")).toBe("revoked");
    expect(await revokeAdmin(testDb.db, "76113")).toBe("absent");
    expect(await listAdmins(testDb.db)).toEqual([]);
  });

  it("refuses anything but a 5-digit id", async () => {
    await expect(grantAdmin(testDb.db, "7611")).rejects.toThrow("cinq chiffres");
    await expect(revokeAdmin(testDb.db, undefined)).rejects.toThrow("cinq chiffres");
  });
});

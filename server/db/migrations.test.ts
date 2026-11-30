import { afterEach, describe, expect, it } from "vite-plus/test";
import type { PGlite } from "@electric-sql/pglite";

import { emptyPglite, migratePglite } from "./testing/test-db.ts";

// A fresh PGlite plus the whole schema takes seconds.
describe("migrations", { timeout: 60_000 }, () => {
  let client: PGlite | undefined;
  afterEach(async () => {
    await client?.close();
    client = undefined;
  });

  it("apply on an empty database, then have nothing left to do", async () => {
    client = await emptyPglite();
    expect(await migratePglite(client)).toEqual(["0000_baseline", "0001_dc_auth", "0002_logos"]);
    expect(await migratePglite(client)).toEqual([]);
  });

  it("create the schema of the Supabase era with the dc-auth and logo additions", async () => {
    client = await emptyPglite();
    await migratePglite(client);
    const { rows } = await client.query<{ count: number }>(
      "SELECT count(*)::int AS count FROM information_schema.tables WHERE table_schema = 'public'",
    );
    // 27 tables of the Supabase schema + company_logos.
    expect(rows[0]?.count).toBe(28);
    const { rows: columns } = await client.query<{ column_name: string }>(
      "SELECT column_name FROM information_schema.columns WHERE table_schema = 'auth' AND table_name = 'users' ORDER BY ordinal_position",
    );
    expect(columns.map((c) => c.column_name)).toEqual([
      "id",
      "created_at",
      "subject",
      "dreadcast_id",
      "name",
      "last_sign_in_at",
    ]);
  });

  it("refuse a database that has tables but no migration history", async () => {
    client = await emptyPglite();
    await client.exec("CREATE TABLE public.stray (id int)");
    await expect(migratePglite(client)).rejects.toThrow(/without migration history/);
  });
});

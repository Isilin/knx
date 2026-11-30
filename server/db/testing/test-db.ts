import { PGlite } from "@electric-sql/pglite";
import { btree_gist } from "@electric-sql/pglite/contrib/btree_gist";
import { pgcrypto } from "@electric-sql/pglite/contrib/pgcrypto";
import { drizzle } from "drizzle-orm/pglite";
import { readFile, readdir } from "node:fs/promises";
import { fileURLToPath } from "node:url";

import type { Db } from "../client.ts";
import { migrate } from "../migrate.ts";

export const MIGRATIONS_DIR = fileURLToPath(new URL("../migrations", import.meta.url));
const SEEDS_DIR = fileURLToPath(new URL("../seeds", import.meta.url));

/** Extensions the migrations create (schema extensions, as on Supabase). */
const extensions = { pgcrypto, btree_gist };

export interface TestDb {
  /** Application database: queries go through withAnon / withUser. */
  readonly db: Db;
  /** Superuser connection, for fixtures that bypass row level security. */
  readonly admin: PGlite;
  readonly close: () => Promise<void>;
}

/** Runs the migrations of `dir` on a PGlite client. */
export const migratePglite = (client: PGlite, dir = MIGRATIONS_DIR) =>
  migrate(
    {
      query: (text, params) => client.query(text, params as Array<unknown>),
      exec: (text) => client.exec(text),
    },
    dir,
  );

/** A fresh, empty PGlite with the extensions the schema needs. */
export const emptyPglite = () => PGlite.create({ extensions });

const migratedImage = async (seed: boolean): Promise<Blob> => {
  const client = await emptyPglite();
  await migratePglite(client);
  if (seed) {
    for (const file of (await readdir(SEEDS_DIR)).sort()) {
      await client.exec(await readFile(`${SEEDS_DIR}/${file}`, "utf8"));
    }
  }
  const image = await client.dumpDataDir("none");
  await client.close();
  return image;
};

// Migrating takes seconds: done once per test file and seed option, each
// database then starts from a copy.
const images = new Map<boolean, Promise<Blob>>();

/** A fresh in-memory Postgres (PGlite), migrated, and seeded on request. */
export const makeTestDb = async ({ seed = false }: { seed?: boolean } = {}): Promise<TestDb> => {
  let image = images.get(seed);
  if (!image) {
    image = migratedImage(seed);
    images.set(seed, image);
  }
  const admin = await PGlite.create({ extensions, loadDataDir: await image });
  return {
    db: drizzle(admin) as unknown as Db,
    admin,
    close: () => admin.close(),
  };
};

/** Creates an account (auth.users) and returns its id. */
export const createUser = async (
  { admin }: TestDb,
  dreadcastId: string,
  name = `Perso ${dreadcastId}`,
): Promise<string> => {
  const { rows } = await admin.query<{ id: string }>(
    "INSERT INTO auth.users (dreadcast_id, name) VALUES ($1, $2) RETURNING id",
    [dreadcastId, name],
  );
  const [row] = rows;
  if (!row) {
    throw new Error("User not created");
  }
  return row.id;
};

/** Creates an administrator (auth.users + admins) and returns its id. */
export const createAdmin = async (testDb: TestDb, dreadcastId = "76113"): Promise<string> => {
  const id = await createUser(testDb, dreadcastId);
  await testDb.admin.query("INSERT INTO public.admins (user_id) VALUES ($1)", [id]);
  return id;
};

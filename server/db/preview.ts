import { readFile, readdir } from "node:fs/promises";
import { join } from "node:path";

import { grantAdmin } from "../admin/admin.commands.ts";
import type { Db } from "./client.ts";
import { migrate, type MigrationConnection } from "./migrate.ts";

export interface PreviewReport {
  readonly applied: ReadonlyArray<string>;
  /** Seed files loaded; none when the database already had companies. */
  readonly seeds: ReadonlyArray<string>;
  readonly admins: ReadonlyArray<string>;
}

/** PREVIEW_ADMIN_IDS: Dreadcast ids separated by commas or spaces. */
export const parseAdminIds = (value: string | undefined): Array<string> =>
  (value ?? "").split(/[\s,]+/).filter(Boolean);

/**
 * Prepares the database of a preview: migrates it, seeds it with the sheet's
 * history while it holds no company (the seed starts with a TRUNCATE: a
 * preview's own changes survive its later builds), then makes the given
 * characters administrators ahead of their first sign-in.
 */
export const setupPreviewDatabase = async (
  connection: MigrationConnection,
  db: Db,
  options: {
    readonly migrationsDir: string;
    readonly seedsDir: string;
    readonly adminIds: ReadonlyArray<string>;
  },
): Promise<PreviewReport> => {
  const applied = await migrate(connection, options.migrationsDir);

  const { rows } = await connection.query("SELECT count(*)::int AS count FROM public.companies");
  const seeds: Array<string> = [];
  if (Number(rows[0]?.count ?? 0) === 0) {
    for (const file of (await readdir(options.seedsDir)).filter((f) => f.endsWith(".sql")).sort()) {
      await connection.exec(await readFile(join(options.seedsDir, file), "utf8"));
      seeds.push(file);
    }
  }

  for (const id of options.adminIds) {
    await grantAdmin(db, id);
  }
  return { applied, seeds, admins: [...options.adminIds] };
};

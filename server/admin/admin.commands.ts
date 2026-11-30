import { sql } from "drizzle-orm";

import { rows, type Db } from "../db/client.ts";

const DREADCAST_ID = /^[0-9]{5}$/;

const checkId = (dreadcastId: string | undefined): string => {
  if (!dreadcastId || !DREADCAST_ID.test(dreadcastId)) {
    throw new Error("Id Dreadcast attendu : cinq chiffres.");
  }
  return dreadcastId;
};

/**
 * Makes the character an administrator of KNX. Its account may not exist
 * yet: it is prepared, and its first sign-in through dc-auth takes it.
 */
export const grantAdmin = (db: Db, id: string | undefined): Promise<"granted" | "already"> =>
  db.transaction(async (tx) => {
    const dreadcastId = checkId(id);
    const [user] = await rows<{ id: string }>(
      tx,
      sql`insert into auth.users (dreadcast_id) values (${dreadcastId})
          on conflict (dreadcast_id) do update set dreadcast_id = excluded.dreadcast_id
          returning id`,
    );
    if (!user) {
      throw new Error("No user row");
    }
    const granted = await rows(
      tx,
      sql`insert into public.admins (user_id) values (${user.id})
          on conflict do nothing returning user_id`,
    );
    return granted.length > 0 ? "granted" : "already";
  });

/** Takes the administrator role back. */
export const revokeAdmin = async (
  db: Db,
  id: string | undefined,
): Promise<"revoked" | "absent"> => {
  const dreadcastId = checkId(id);
  const revoked = await rows(
    db,
    sql`delete from public.admins a using auth.users u
        where a.user_id = u.id and u.dreadcast_id = ${dreadcastId}
        returning a.user_id`,
  );
  return revoked.length > 0 ? "revoked" : "absent";
};

export interface AdminRow {
  readonly dreadcastId: string | null;
  readonly name: string | null;
  /** False until the first sign-in through dc-auth. */
  readonly signedIn: boolean;
}

export const listAdmins = async (db: Db): Promise<Array<AdminRow>> =>
  (
    await rows<{ dreadcast_id: string | null; name: string | null; signed_in: boolean }>(
      db,
      sql`select u.dreadcast_id, u.name, u.subject is not null as signed_in
          from public.admins a join auth.users u on u.id = a.user_id
          order by u.dreadcast_id`,
    )
  ).map((r) => ({ dreadcastId: r.dreadcast_id, name: r.name, signedIn: r.signed_in }));

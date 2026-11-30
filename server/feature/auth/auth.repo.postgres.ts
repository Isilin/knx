import type { Identity } from "@isilin/dc-auth-client";
import { sql } from "drizzle-orm";

import { jsonRows, rows, withUser, type Db } from "../../db/client.ts";

/** The signed-in user of a request (see loadUser). */
export interface KnxUser {
  readonly userId: string;
  /** Id of the Dreadcast character (5 digits): the dc-auth login. */
  readonly dreadcastId: string;
  readonly name: string;
  readonly isAdmin: boolean;
}

/** investor_accounts.display_name holds 1 to 60 characters. */
const displayName = ({ name, dreadcastId }: Identity) => name.trim().slice(0, 60) || dreadcastId;

/**
 * The account behind a dc-auth identity, created on its first sign-in. Runs as
 * the server's own role: auth.users is out of reach of the API roles.
 *
 * - By subject (dc-auth's stable id): the usual case.
 * - Else by dreadcast_id: a row prepared before the first sign-in (the admin
 *   migrated from Supabase, an admin granted ahead with the CLI), or an
 *   account dc-auth re-created for the same character: the identity takes it.
 * - Else a new row.
 *
 * Every account is an investor from the start: its investor_accounts row is
 * created along, and its display name follows the character's name.
 */
export const linkIdentity = (db: Db, identity: Identity): Promise<string> =>
  db.transaction(async (tx) => {
    const { subject, dreadcastId, name } = identity;
    const [bySubject] = await rows<{ id: string }>(
      tx,
      sql`update auth.users set name = ${name}, last_sign_in_at = now()
          where subject = ${subject} returning id`,
    );
    const [byCharacter] = bySubject
      ? [bySubject]
      : await rows<{ id: string }>(
          tx,
          sql`update auth.users set subject = ${subject}, name = ${name}, last_sign_in_at = now()
              where dreadcast_id = ${dreadcastId} returning id`,
        );
    const [user] = byCharacter
      ? [byCharacter]
      : await rows<{ id: string }>(
          tx,
          sql`insert into auth.users (subject, dreadcast_id, name, last_sign_in_at)
              values (${subject}, ${dreadcastId}, ${name}, now()) returning id`,
        );
    if (!user) {
      throw new Error("No user row for this identity");
    }
    await tx.execute(
      sql`insert into public.investor_accounts (user_id, login, display_name)
          values (${user.id}, ${dreadcastId}, ${displayName(identity)})
          on conflict (user_id) do update set display_name = excluded.display_name`,
    );
    return user.id;
  });

/** The user of a session; null refuses it (account deleted meanwhile). */
export const loadUser = async (db: Db, userId: string): Promise<KnxUser | null> => {
  const [row] = await rows<{
    id: string;
    dreadcast_id: string | null;
    name: string | null;
    is_admin: boolean;
  }>(
    db,
    sql`select u.id, u.dreadcast_id, u.name,
               exists (select 1 from public.admins a where a.user_id = u.id) as is_admin
        from auth.users u where u.id = ${userId}`,
  );
  if (!row?.dreadcast_id) {
    return null;
  }
  return {
    userId: row.id,
    dreadcastId: row.dreadcast_id,
    name: row.name ?? row.dreadcast_id,
    isAdmin: row.is_admin,
  };
};

/**
 * The user's investor account as the front reads it (every column, PostgREST
 * form), through row level security.
 */
export const investorAccountOf = async (db: Db, user: KnxUser): Promise<object | null> => {
  const [account] = await withUser(db, user, (tx) =>
    jsonRows<object>(tx, sql`select * from public.investor_accounts where user_id = auth.uid()`),
  );
  return account ?? null;
};

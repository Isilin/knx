import { sql, type SQL } from "drizzle-orm";
import type { NodePgQueryResultHKT } from "drizzle-orm/node-postgres";
import type { PgDatabase } from "drizzle-orm/pg-core";

/**
 * A Drizzle database used as a query runner (no table schema: the responses
 * are built by Postgres itself, see `jsonRows`). node-postgres in production,
 * PGlite in tests; both return raw results with `rows`.
 */
export type Db = PgDatabase<NodePgQueryResultHKT, Record<string, never>>;

/** Transaction of withAnon / withUser: queries run under its role. */
export type Tx = Parameters<Parameters<Db["transaction"]>[0]>[0];

/** The signed-in user, as the policies and SQL functions see it (auth.uid()). */
export interface UserClaims {
  readonly userId: string;
}

/**
 * Failure of a database call: the Postgres error code (42501, 23505...) and
 * message, which the SQL functions write for the operator.
 */
export class DbError extends Error {
  readonly code: string | undefined;

  constructor({ code, message }: { code?: string; message: string }) {
    super(message);
    this.name = "DbError";
    this.code = code;
  }
}

interface PgErrorLike {
  readonly code?: unknown;
  readonly message: string;
}

const isPgErrorLike = (value: unknown): value is PgErrorLike => value instanceof Error;

/**
 * Errors a route throws on purpose inside a transaction (HttpError, by name:
 * the database layer does not depend on the HTTP one) keep their status;
 * everything else is a database or driver failure.
 */
const isFromDatabase = (error: unknown): boolean =>
  !(error instanceof Error && error.name === "HttpError");

/** Database failures as DbError: Drizzle wraps them, the driver error is the cause. */
export const toDbError = (error: unknown): DbError => {
  if (error instanceof DbError) {
    return error;
  }
  const cause = error instanceof Error && isPgErrorLike(error.cause) ? error.cause : error;
  if (isPgErrorLike(cause)) {
    return new DbError({
      code: typeof cause.code === "string" ? cause.code : undefined,
      message: cause.message,
    });
  }
  return new DbError({ message: "Unknown database error" });
};

/**
 * Like PostgREST: the transaction runs as the anon or authenticated role with
 * the request claims, so row level security and auth.uid() apply. The session
 * time zone is UTC, as PostgREST's: timestamps keep the same JSON form.
 */
const actAs = (role: "anon" | "authenticated", claims: object) => sql`
  select
    set_config('role', ${role}, true),
    set_config('request.jwt.claims', ${JSON.stringify(claims)}, true),
    set_config('TimeZone', 'UTC', true)
`;

const runAs = async <A>(
  db: Db,
  role: "anon" | "authenticated",
  claims: object,
  work: (tx: Tx) => Promise<A>,
): Promise<A> => {
  try {
    return await db.transaction(async (tx) => {
      await tx.execute(actAs(role, claims));
      return work(tx);
    });
  } catch (error) {
    // Errors of the work itself (an HttpError of a route) pass through.
    throw isFromDatabase(error) ? toDbError(error) : error;
  }
};

/** Runs `work` as a visitor (role anon). */
export const withAnon = <A>(db: Db, work: (tx: Tx) => Promise<A>) =>
  runAs(db, "anon", { role: "anon" }, work);

/** Runs `work` as the signed-in user (role authenticated, auth.uid()). */
export const withUser = <A>(db: Db, { userId }: UserClaims, work: (tx: Tx) => Promise<A>) =>
  runAs(db, "authenticated", { sub: userId, role: "authenticated" }, work);

/** Rows of a query, as the driver returns them. */
export const rows = async <T>(tx: Tx | Db, query: SQL): Promise<Array<T>> =>
  (await tx.execute(query)).rows as Array<T>;

/**
 * The rows of `query` as JSON built by Postgres (json_agg), the way PostgREST
 * builds its responses: bigint and numeric as numbers, timestamptz in ISO form,
 * so the front receives exactly what supabase-js gave it.
 */
export const jsonRows = async <T>(tx: Tx, query: SQL): Promise<Array<T>> => {
  const [row] = await rows<{ data: Array<T> }>(
    tx,
    sql`select coalesce(json_agg(t), '[]'::json) as data from (${query}) t`,
  );
  return row?.data ?? [];
};

/** The value of a scalar expression (an RPC call) as JSON, like PostgREST's /rpc. */
export const jsonValue = async <T>(tx: Tx, expression: SQL): Promise<T> => {
  const [row] = await rows<{ data: T }>(tx, sql`select to_json(${expression}) as data`);
  return row?.data as T;
};

import { z } from "@hono/zod-openapi";
import type { Context, MiddlewareHandler } from "hono";
import { Hono } from "hono";

import { withAnon, withUser, type Db, type Tx } from "../../db/client.ts";
import type { AuthMiddlewares } from "../../platform/auth.ts";
import { noStore } from "../../platform/cache.ts";
import { badRequest } from "../../platform/http-errors.ts";
import type { KnxUser } from "../auth/auth.repo.postgres.ts";

/**
 * Who may call a data route. The database still decides what each one may
 * see or do (row level security, checks in the SQL functions): this only
 * picks the role the query runs as, and turns visitors and players away
 * early where the answer can only be a refusal.
 *
 * - caller: anyone, as a visitor (role anon) or as the signed-in user;
 * - user: a signed-in user (the SQL functions check admin or ownership);
 * - admin: an administrator (writes to the reference tables).
 */
export type Access = "caller" | "user" | "admin";

export interface RouteInput<B> {
  readonly body: B;
  /** The `:id` path parameter, when the path has one. */
  readonly id: string;
  readonly user: KnxUser | null;
}

export interface DataRoute<S extends z.ZodType = z.ZodType> {
  readonly method: "get" | "post" | "patch" | "put" | "delete";
  /** Hono path under /api, `:id` for a parameter. */
  readonly path: string;
  readonly access: Access;
  /** JSON body, validated; absent for routes without one. */
  readonly body?: S;
  /** The query, in the transaction of the caller's role; its result is the response. */
  readonly run: (tx: Tx, input: RouteInput<z.infer<S>>) => Promise<unknown>;
}

/** Declares a route, inferring the type of its body from the schema. */
export const route = <S extends z.ZodType = z.ZodUndefined>(definition: DataRoute<S>) =>
  definition as unknown as DataRoute;

const parseBody = async (c: Context, schema: z.ZodType | undefined): Promise<unknown> => {
  if (!schema) {
    return undefined;
  }
  const raw: unknown = await c.req.json().catch(() => {
    throw badRequest("Requête invalide : corps JSON attendu.", "INVALID_PAYLOAD");
  });
  const parsed = schema.safeParse(raw);
  if (!parsed.success) {
    const issue = parsed.error.issues[0];
    const where = issue?.path.length ? ` (${issue.path.join(".")})` : "";
    throw badRequest(
      `Requête invalide${where} : ${issue?.message ?? "corps refusé"}.`,
      "INVALID_PAYLOAD",
    );
  }
  return parsed.data;
};

/**
 * Mounts data routes. Responses are the JSON the SQL builds (jsonRows /
 * jsonValue), never cached: they depend on who asks. A route whose query
 * returns nothing answers 204.
 */
export const mountDataRoutes = (
  db: Db,
  auth: AuthMiddlewares,
  routes: ReadonlyArray<DataRoute>,
) => {
  const router = new Hono();
  for (const definition of routes) {
    const gate: MiddlewareHandler =
      definition.access === "admin"
        ? auth.requireAdmin
        : definition.access === "user"
          ? auth.requireUser
          : auth.optionalUser;
    const handler: MiddlewareHandler = async (c) => {
      const user = (c.get as (key: string) => KnxUser | null | undefined)(
        definition.access === "caller" ? "maybeUser" : "user",
      );
      const body = await parseBody(c, definition.body);
      const input = { body, id: c.req.param("id") ?? "", user: user ?? null };
      const work = (tx: Tx) => definition.run(tx, input);
      const result = await (user ? withUser(db, user, work) : withAnon(db, work));
      return result === undefined ? c.body(null, 204) : c.json(result as object);
    };
    router.on(definition.method.toUpperCase(), definition.path, noStore, gate, handler);
  }
  return router;
};

// --- Schemas of the request bodies, in the front's terms -----------------------

/** A database id, as the front holds it (string) or as a number. */
export const id = z
  .union([z.string().regex(/^\d+$/), z.number().int().nonnegative()])
  .transform(Number);
/** An account id: the uuid shape, without the RFC version checks of z.uuid(). */
export const uuid = z
  .string()
  .regex(
    /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i,
    "identifiant de compte attendu",
  );
export const isoDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "date AAAA-MM-JJ attendue");
export const int = z.number().int();
export const amount = z.number();
export const text = z.string();
export const optionalText = z.string().nullable().optional();
export const json = z.unknown();

/** The `:id` path parameter as a number, refused when it is not one. */
export const numericId = (raw: string): number => {
  if (!/^\d+$/.test(raw)) {
    throw badRequest("Identifiant invalide.", "INVALID_PAYLOAD");
  }
  return Number(raw);
};

/** The `:id` path parameter as an account id (uuid). */
export const accountId = (raw: string): string => {
  if (!uuid.safeParse(raw).success) {
    throw badRequest("Identifiant de compte invalide.", "INVALID_PAYLOAD");
  }
  return raw;
};

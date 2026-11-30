import { z } from "@hono/zod-openapi";
import { sql, type SQL } from "drizzle-orm";

import { rows, type Tx } from "../../db/client.ts";
import { notFound } from "../../platform/http-errors.ts";
import {
  accountId,
  amount,
  id,
  int,
  isoDate,
  json,
  numericId,
  optionalText,
  route,
  text,
  type DataRoute,
} from "./define.ts";

/** A column value: plain (a query parameter) or already SQL (casts). */
type Values = Readonly<Record<string, unknown>>;

const jsonb = (value: unknown): SQL => sql`${JSON.stringify(value ?? null)}::jsonb`;

const valueOf = (value: unknown): SQL =>
  value instanceof Object && "getSQL" in value ? (value as SQL) : sql`${value ?? null}`;

const insertRow = async (tx: Tx, table: string, values: Values): Promise<undefined> => {
  const columns = Object.keys(values);
  await tx.execute(
    sql`insert into ${sql.identifier("public")}.${sql.identifier(table)}
        (${sql.join(
          columns.map((c) => sql.identifier(c)),
          sql`, `,
        )})
        values (${sql.join(
          columns.map((c) => valueOf(values[c])),
          sql`, `,
        )})`,
  );
  return undefined;
};

/**
 * Updates one row. Row level security turns a refused update into zero rows,
 * as an unknown id does: both answer 404.
 */
const updateRow = async (
  tx: Tx,
  table: string,
  key: { readonly column: string; readonly value: unknown },
  values: Values,
): Promise<undefined> => {
  const columns = Object.keys(values);
  if (columns.length === 0) {
    return undefined;
  }
  const updated = await rows(
    tx,
    sql`update ${sql.identifier("public")}.${sql.identifier(table)}
        set ${sql.join(
          columns.map((c) => sql`${sql.identifier(c)} = ${valueOf(values[c])}`),
          sql`, `,
        )}
        where ${sql.identifier(key.column)} = ${key.value}
        returning 1`,
  );
  if (updated.length === 0) {
    throw notFound("Modification refusée ou élément introuvable.");
  }
  return undefined;
};

const deleteRow = async (tx: Tx, table: string, rowId: number): Promise<undefined> => {
  const deleted = await rows(
    tx,
    sql`delete from ${sql.identifier("public")}.${sql.identifier(table)}
        where id = ${rowId} returning 1`,
  );
  if (deleted.length === 0) {
    throw notFound("Suppression refusée ou élément introuvable.");
  }
  return undefined;
};

/** POST /<path> creates, PUT /<path>/:id replaces, DELETE /<path>/:id deletes. */
const crud = <S extends z.ZodType>(
  path: string,
  table: string,
  body: S,
  columns: (value: z.infer<S>) => Values,
): Array<DataRoute> => [
  route({
    method: "post",
    path,
    access: "admin",
    body,
    run: (tx, input) => insertRow(tx, table, columns(input.body)),
  }),
  route({
    method: "put",
    path: `${path}/:id`,
    access: "admin",
    body,
    run: (tx, input) =>
      updateRow(tx, table, { column: "id", value: numericId(input.id) }, columns(input.body)),
  }),
  route({
    method: "delete",
    path: `${path}/:id`,
    access: "admin",
    run: (tx, input) => deleteRow(tx, table, numericId(input.id)),
  }),
];

const nullableInt = int.nullable();

/**
 * Writes to the reference tables (companies, profiles, consortiums, events,
 * ratings, price settings, operations, balance sheets, wages, dividend
 * policies). Administrators only; the policies check it again.
 */
export const tableRoutes = [
  route({
    method: "patch",
    path: "/companies/:id",
    access: "admin",
    body: z.object({ creationOverride: isoDate.nullable().optional() }),
    run: (tx, { body, id: raw }) =>
      updateRow(
        tx,
        "companies",
        { column: "id", value: numericId(raw) },
        body.creationOverride === undefined ? {} : { creation_override: body.creationOverride },
      ),
  }),
  route({
    method: "patch",
    path: "/profiles/:id",
    access: "admin",
    body: z.object({
      sector: z.string().nullable().optional(),
      district: z.string().nullable().optional(),
      hidden: z.boolean().optional(),
    }),
    run: (tx, { body, id: raw }) =>
      updateRow(
        tx,
        "company_profiles",
        { column: "id", value: numericId(raw) },
        Object.fromEntries(Object.entries(body).filter(([, v]) => v !== undefined)),
      ),
  }),
  route({
    method: "delete",
    path: "/profiles/:id/logo",
    access: "admin",
    run: async (tx, { id: raw }) => {
      await tx.execute(sql`select public.clear_company_logo(${numericId(raw)})`);
      return undefined;
    },
  }),
  route({
    method: "put",
    path: "/accounts/:id/insiders",
    access: "admin",
    body: z.object({ profileIds: z.array(id) }),
    run: (tx, { body, id: raw }) =>
      updateRow(
        tx,
        "investor_accounts",
        { column: "user_id", value: accountId(raw) },
        { insider_of: sql`${`{${body.profileIds.join(",")}}`}::bigint[]` },
      ),
  }),

  ...crud("/consortiums", "consortiums", z.object({ name: text, color: text }), (b) => ({
    name: b.name.trim(),
    color: b.color,
  })),
  ...crud(
    "/company-events",
    "company_events",
    z.object({ companyId: id, date: isoDate, kind: text, details: json, note: optionalText }),
    (b) => ({
      company_id: b.companyId,
      occurred_on: b.date,
      kind: b.kind,
      details: jsonb(b.details ?? {}),
      note: b.note ?? null,
    }),
  ),
  ...crud(
    "/market-events",
    "market_events",
    z.object({
      date: isoDate,
      label: optionalText,
      title: text,
      description: optionalText,
      span: int,
    }),
    (b) => ({
      occurred_on: b.date,
      label: b.label ?? null,
      title: b.title,
      description: b.description ?? null,
      span_days: b.span,
    }),
  ),
  ...crud(
    "/security-operations",
    "security_operations",
    z.object({
      companyId: id,
      date: isoDate,
      kind: text,
      shares: nullableInt,
      ratio: nullableInt,
      note: optionalText,
    }),
    (b) => ({
      company_id: b.companyId,
      occurred_on: b.date,
      kind: b.kind,
      shares: b.shares,
      ratio: b.ratio,
      note: b.note ?? null,
    }),
  ),
  ...crud(
    "/balance-sheets",
    "company_balance_sheets",
    z.object({
      companyId: id,
      date: isoDate,
      land: nullableInt,
      building: nullableInt,
      fittings: nullableInt,
      stock: nullableInt,
      source: text,
      note: optionalText,
    }),
    (b) => ({
      company_id: b.companyId,
      stated_on: b.date,
      land: b.land,
      building: b.building,
      fittings: b.fittings,
      stock: b.stock,
      source: b.source,
      note: b.note ?? null,
    }),
  ),
  ...crud(
    "/wage-figures",
    "company_wage_figures",
    z.object({ companyId: id, date: isoDate, wage: int, source: text, note: optionalText }),
    (b) => ({
      company_id: b.companyId,
      stated_on: b.date,
      wage: b.wage,
      source: b.source,
      note: b.note ?? null,
    }),
  ),

  // Insert and delete only: a rating or a price setting is replaced by a new one.
  ...crud(
    "/ratings",
    "company_ratings",
    z.object({
      companyId: id,
      date: isoDate,
      method: text,
      category: text,
      confidence: text,
      outlook: text,
      score: amount,
      axes: json,
      criteria: json,
      inputs: json,
      district: optionalText,
      rationale: optionalText,
    }),
    (b) => ({
      company_id: b.companyId,
      rated_on: b.date,
      method: b.method,
      category: b.category,
      confidence: b.confidence,
      outlook: b.outlook,
      score: b.score,
      axes: jsonb(b.axes),
      criteria: jsonb(b.criteria),
      inputs: jsonb(b.inputs),
      district: b.district ?? null,
      rationale: b.rationale ?? null,
    }),
  ).filter((r) => r.method !== "put"),
  route({
    method: "post",
    path: "/valuation-settings",
    access: "admin",
    body: z.object({ date: isoDate, method: text, params: json, note: optionalText }),
    run: (tx, { body }) =>
      insertRow(tx, "valuation_settings", {
        published_on: body.date,
        method: body.method,
        params: jsonb(body.params),
        note: body.note ?? null,
      }),
  }),
  ...crud(
    "/dividend-policies",
    "dividend_policies",
    z.object({ companyId: id, decidedOn: isoDate, policy: text, note: optionalText }),
    (b) => ({
      company_id: b.companyId,
      decided_on: b.decidedOn,
      policy: b.policy,
      note: b.note?.trim() || null,
    }),
  ).filter((r) => r.method !== "put"),
];

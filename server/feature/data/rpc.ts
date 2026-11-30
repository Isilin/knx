import { z } from "@hono/zod-openapi";
import { sql, type SQL } from "drizzle-orm";

import { jsonValue, type Tx } from "../../db/client.ts";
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
  uuid,
} from "./define.ts";

/**
 * Runs a SQL function. The front uses none of their results (ids of what they
 * create), so the route answers 204; void functions could not go through
 * to_json anyway.
 */
const call = async (tx: Tx, expression: SQL): Promise<undefined> => {
  await tx.execute(sql`select ${expression}`);
  return undefined;
};

const jsonb = (value: unknown) => sql`${JSON.stringify(value)}::jsonb`;
const bigints = (values: ReadonlyArray<number>) => sql`${`{${values.join(",")}}`}::bigint[]`;
const note = (value: string | null | undefined) => value ?? null;

/** A resolved report row, as the publication functions read it. */
const ReportRow = z.object({
  companyId: z.string().nullable(),
  profileId: z.string().nullable().optional(),
  name: text,
  rank: int.nullable(),
  chiffre: amount,
  capital: amount.nullable(),
  employees: int.nullable(),
});
const rowPayload = (r: z.infer<typeof ReportRow>) => ({
  company_id: r.companyId,
  profile_id: r.profileId ?? null,
  name: r.name,
  rank: r.rank,
  chiffre: r.chiffre,
  capital: r.capital,
  employees: r.employees,
});
const closures = z.array(id);

/**
 * The SQL functions of the reports, the market, the accounts and the module
 * keys. They check admin rights or ownership themselves, and raise their
 * refusals with a message written for the operator.
 */
export const rpcRoutes = [
  // --- Reports -----------------------------------------------------------------
  route({
    method: "post",
    path: "/reports/publish",
    access: "user",
    body: z.object({
      date: isoDate,
      source: text,
      rows: z.array(ReportRow),
      closures,
      replace: z.boolean(),
    }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.publish_snapshot(p_taken_on => ${body.date}::date,
              p_source => ${body.source}::public.snapshot_source,
              p_rows => ${jsonb(body.rows.map(rowPayload))},
              p_closures => ${bigints(body.closures)}, p_replace => ${body.replace})`,
      ),
  }),
  route({
    method: "post",
    path: "/reports/withdraw",
    access: "user",
    body: z.object({ date: isoDate }),
    run: (tx, { body }) =>
      call(tx, sql`public.withdraw_snapshot(p_taken_on => ${body.date}::date)`),
  }),
  route({
    method: "post",
    path: "/reports/pending/:id/publish",
    access: "user",
    body: z.object({ rows: z.array(ReportRow), closures }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.publish_pending_snapshot(p_id => ${numericId(raw)},
              p_rows => ${jsonb(body.rows.map(rowPayload))}, p_closures => ${bigints(body.closures)})`,
      ),
  }),
  route({
    method: "post",
    path: "/reports/pending/:id/reject",
    access: "user",
    run: (tx, { id: raw }) =>
      call(tx, sql`public.reject_pending_snapshot(p_id => ${numericId(raw)})`),
  }),
  route({
    method: "put",
    path: "/profiles/:id/memberships",
    access: "user",
    body: z.object({
      periods: z.array(
        z.object({ consortiumId: id, joinedOn: isoDate.nullable(), leftOn: isoDate.nullable() }),
      ),
    }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.set_memberships(p_profile_id => ${numericId(raw)}, p_periods => ${jsonb(
          body.periods.map((m) => ({
            consortium_id: m.consortiumId,
            joined_on: m.joinedOn,
            left_on: m.leftOn,
          })),
        )})`,
      ),
  }),

  // --- Cash --------------------------------------------------------------------
  route({
    method: "post",
    path: "/cash/withdrawals",
    access: "user",
    body: z.object({ amount: int, note: optionalText }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.request_withdrawal(p_amount => ${body.amount}, p_note => ${note(body.note)})`,
      ),
  }),
  route({
    method: "post",
    path: "/cash/withdrawals/:id/cancel",
    access: "user",
    run: (tx, { id: raw }) => call(tx, sql`public.cancel_withdrawal(p_id => ${numericId(raw)})`),
  }),
  route({
    method: "post",
    path: "/cash/withdrawals/:id/settle",
    access: "user",
    run: (tx, { id: raw }) => call(tx, sql`public.settle_withdrawal(p_id => ${numericId(raw)})`),
  }),
  route({
    method: "post",
    path: "/cash/deposits",
    access: "user",
    body: z.object({ accountId: uuid, amount: int, note: optionalText }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.record_deposit(p_account => ${body.accountId}::uuid, p_amount => ${body.amount},
              p_note => ${note(body.note)})`,
      ),
  }),

  // --- Market ------------------------------------------------------------------
  route({
    method: "post",
    path: "/market/orders",
    access: "user",
    body: z.object({
      companyId: id,
      side: text,
      quantity: int,
      limit: amount,
      sessions: int,
    }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.place_order(p_company => ${body.companyId}, p_side => ${body.side},
              p_quantity => ${body.quantity}, p_limit => ${body.limit}, p_sessions => ${body.sessions})`,
      ),
  }),
  route({
    method: "post",
    path: "/market/orders/:id/cancel",
    access: "user",
    run: (tx, { id: raw }) => call(tx, sql`public.cancel_order(p_id => ${numericId(raw)})`),
  }),
  route({
    method: "put",
    path: "/market/ranking/visibility",
    access: "user",
    body: z.object({ value: z.boolean() }),
    run: (tx, { body }) => call(tx, sql`public.set_public_ranking(p_value => ${body.value})`),
  }),
  route({
    method: "post",
    path: "/market/sessions",
    access: "user",
    body: z.object({ date: isoDate }),
    run: (tx, { body }) => call(tx, sql`public.open_session(p_date => ${body.date}::date)`),
  }),
  route({
    method: "post",
    path: "/market/sessions/:id/close",
    access: "user",
    body: z.object({
      reportDate: isoDate,
      references: z.array(z.object({ companyId: id, shares: amount, reference: amount })),
      params: json,
    }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.close_session(p_session => ${numericId(raw)}, p_report => ${body.reportDate}::date,
              p_prices => ${jsonb(
                body.references.map((p) => ({
                  company_id: p.companyId,
                  shares: p.shares,
                  reference: p.reference,
                })),
              )}, p_params => ${jsonb(body.params)})`,
      ),
  }),
  route({
    method: "post",
    path: "/market/offers",
    access: "user",
    body: z.object({
      companyId: id,
      kind: text,
      shares: int,
      price: amount,
      note: optionalText,
    }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.create_offer(p_company => ${body.companyId}, p_shares => ${body.shares},
              p_price => ${body.price}, p_note => ${note(body.note)}, p_kind => ${body.kind})`,
      ),
  }),
  route({
    method: "post",
    path: "/market/offers/:id/cancel",
    access: "user",
    run: (tx, { id: raw }) => call(tx, sql`public.cancel_offer(p_id => ${numericId(raw)})`),
  }),
  route({
    method: "post",
    path: "/market/offers/:id/subscribe",
    access: "user",
    body: z.object({ quantity: int }),
    run: (tx, { body, id: raw }) =>
      call(tx, sql`public.subscribe(p_offer => ${numericId(raw)}, p_quantity => ${body.quantity})`),
  }),

  // --- Dividends ---------------------------------------------------------------
  route({
    method: "post",
    path: "/dividends",
    access: "user",
    body: z.object({ companyId: id, perShare: amount, note: optionalText }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.declare_dividend(p_company => ${body.companyId}, p_per_share => ${body.perShare},
              p_note => ${note(body.note)})`,
      ),
  }),
  route({
    method: "post",
    path: "/dividends/:id/cancel",
    access: "user",
    body: z.object({ reason: optionalText }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.cancel_dividend(p_id => ${numericId(raw)}, p_reason => ${note(body.reason)})`,
      ),
  }),

  // --- Freezes and successions -------------------------------------------------
  route({
    method: "post",
    path: "/accounts/:id/freeze",
    access: "user",
    body: z.object({ reason: text, note: optionalText }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.freeze_account(p_account => ${accountId(raw)}::uuid, p_reason => ${body.reason},
              p_note => ${note(body.note)})`,
      ),
  }),
  route({
    method: "post",
    path: "/accounts/:id/unfreeze",
    access: "user",
    body: z.object({ outcome: optionalText }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.unfreeze_account(p_account => ${accountId(raw)}::uuid, p_outcome => ${note(body.outcome)})`,
      ),
  }),
  route({
    method: "post",
    path: "/accounts/:id/close",
    access: "user",
    body: z.object({ outcome: optionalText }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.close_account(p_account => ${accountId(raw)}::uuid, p_outcome => ${note(body.outcome)})`,
      ),
  }),
  route({
    method: "post",
    path: "/accounts/transfers",
    access: "user",
    body: z.object({
      fromAccount: uuid,
      toAccount: uuid,
      companyId: id.nullable(),
      quantity: int.nullable(),
      amount: int.nullable(),
      reason: text,
      note: optionalText,
    }),
    run: (tx, { body }) =>
      call(
        tx,
        sql`public.transfer_holdings(p_from => ${body.fromAccount}::uuid, p_to => ${body.toAccount}::uuid,
              p_company => ${body.companyId}::bigint, p_quantity => ${body.quantity}::bigint,
              p_amount => ${body.amount}::bigint, p_reason => ${body.reason},
              p_note => ${note(body.note)})`,
      ),
  }),
  route({
    method: "post",
    path: "/accounts/:id/sell",
    access: "user",
    body: z.object({ companyId: id, quantity: int, limit: amount, sessions: int }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.sell_for_account(p_account => ${accountId(raw)}::uuid, p_company => ${body.companyId},
              p_quantity => ${body.quantity}, p_limit => ${body.limit}, p_sessions => ${body.sessions})`,
      ),
  }),
  route({
    method: "post",
    path: "/accounts/:id/buyback",
    access: "user",
    body: z.object({ companyId: id, quantity: int, price: amount }),
    run: (tx, { body, id: raw }) =>
      call(
        tx,
        sql`public.buyback_shares(p_account => ${accountId(raw)}::uuid, p_company => ${body.companyId},
              p_quantity => ${body.quantity}, p_price => ${body.price})`,
      ),
  }),

  // --- Module keys -------------------------------------------------------------
  route({
    method: "post",
    path: "/api-keys",
    access: "user",
    body: z.object({ name: text }),
    // The one result the front reads: the key, shown once.
    run: (tx, { body }) => jsonValue(tx, sql`public.create_api_key(p_name => ${body.name})`),
  }),
  route({
    method: "post",
    path: "/api-keys/:id/revoke",
    access: "user",
    run: (tx, { id: raw }) => call(tx, sql`public.revoke_api_key(p_id => ${numericId(raw)})`),
  }),
];

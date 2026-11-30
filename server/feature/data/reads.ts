import { sql } from "drizzle-orm";

import { jsonRows, jsonValue } from "../../db/client.ts";
import { route } from "./define.ts";

/**
 * Reads, as the front did them through PostgREST: same columns, same order,
 * rows filtered by row level security (a visitor, a player, an admin each
 * see their own share).
 */
export const readRoutes = [
  /** Everything the pages need at start: the dataset and the price settings. */
  route({
    method: "get",
    path: "/load",
    access: "caller",
    run: async (tx) => ({
      dataset: await jsonValue(tx, sql`public.market_dataset()`),
      valuationSettings: await jsonRows(
        tx,
        sql`select id, published_on, method, params, note
            from public.valuation_settings order by published_on, id`,
      ),
      securityOperations: await jsonRows(
        tx,
        sql`select id, company_id, occurred_on, kind, shares, ratio, note
            from public.security_operations order by occurred_on, id`,
      ),
      balanceSheets: await jsonRows(
        tx,
        sql`select id, company_id, stated_on, land, building, fittings, stock, source, note
            from public.company_balance_sheets order by stated_on, id`,
      ),
      wageFigures: await jsonRows(
        tx,
        sql`select id, company_id, stated_on, wage, source, note
            from public.company_wage_figures order by stated_on, id`,
      ),
    }),
  }),

  route({
    method: "get",
    path: "/accounts",
    access: "caller",
    run: (tx) => jsonRows(tx, sql`select * from public.investor_accounts order by login`),
  }),
  route({
    method: "get",
    path: "/accounts/transfers",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, from_account, to_account, company_id, quantity, amount, reason, note, created_at
            from public.account_transfers order by created_at desc`,
      ),
  }),
  route({
    method: "get",
    path: "/cash/movements",
    access: "caller",
    run: (tx) => jsonRows(tx, sql`select * from public.cash_movements order by requested_at desc`),
  }),

  route({
    method: "get",
    path: "/market/sessions",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, opened_on, closed_on, report_date, status, prices
            from public.market_sessions order by opened_at desc limit 60`,
      ),
  }),
  route({
    method: "get",
    path: "/market/orders",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, session_id, account_id, company_id, side, quantity, limit_price, reserved,
                   status, filled_quantity, fill_price, reason, created_at, closed_at,
                   sessions_left, fees_paid, offer_id
            from public.market_orders order by created_at desc`,
      ),
  }),
  route({
    method: "get",
    path: "/market/trades",
    access: "caller",
    run: (tx) => jsonRows(tx, sql`select * from public.market_trades order by created_at desc`),
  }),
  route({
    method: "get",
    path: "/market/offers",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, kind, company_id, account_id, session_id, shares_offered, price, status,
                   allocated, proceeds, note, created_at
            from public.market_offers order by created_at desc`,
      ),
  }),
  route({
    method: "get",
    path: "/market/share-issues",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, company_id, account_id, quantity, reason, created_at
            from public.share_issues order by created_at`,
      ),
  }),
  route({
    method: "get",
    path: "/market/ranking",
    access: "caller",
    run: (tx) => jsonRows(tx, sql`select * from public.public_ranking()`),
  }),

  route({
    method: "get",
    path: "/dividends/policies",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, company_id, decided_on, policy, note
            from public.dividend_policies order by decided_on, id`,
      ),
  }),
  route({
    method: "get",
    path: "/dividends",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, company_id, account_id, session_id, per_share, status, shares, total, note,
                   reason, paid_on, created_at
            from public.dividends order by created_at desc`,
      ),
  }),
  route({
    method: "get",
    path: "/dividends/payments",
    access: "caller",
    run: (tx) =>
      jsonRows(
        tx,
        sql`select id, dividend_id, account_id, shares, amount, created_at
            from public.dividend_payments order by created_at desc`,
      ),
  }),

  route({
    method: "get",
    path: "/reports/pending",
    access: "caller",
    run: (tx) => jsonValue(tx, sql`public.pending_snapshots()`),
  }),
  route({
    method: "get",
    path: "/api-keys",
    access: "caller",
    run: (tx) => jsonValue(tx, sql`public.list_api_keys()`),
  }),
];

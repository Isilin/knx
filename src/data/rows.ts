// Rows as the API serves them (the JSON Postgres builds, in the PostgREST forms
// supabase-js used to return) and their mapping to the domain types.

import type { CashMovement, FreezeReason, InvestorAccount } from "../domain/investors.ts";
import type {
  AccountTransfer,
  Dividend,
  DividendPayment,
  DividendPolicy,
  MarketOffer,
  MarketOrder,
  MarketSession,
  MarketTrade,
  ShareIssue,
} from "../domain/trading.ts";

export interface AccountRow {
  user_id: string;
  login: string;
  display_name: string;
  note: string | null;
  closed_at: string | null;
  created_at: string;
  /** Absent before the migration of the market sessions. */
  insider_of?: (number | string)[] | null;
  /** Absent before the migration of the ranking. */
  public_ranking?: boolean | null;
  /** Absent before the migration of model C. */
  company_profile_id?: number | string | null;
  /** Absent before the migration of the successions. */
  frozen_at?: string | null;
  freeze_reason?: FreezeReason | null;
  freeze_note?: string | null;
}

export interface MovementRow {
  id: number;
  account_id: string;
  kind: CashMovement["kind"];
  amount: number;
  status: CashMovement["status"];
  note: string | null;
  requested_at: string;
  settled_at: string | null;
  transfer_id?: number | null;
}

export const accountOf = (r: AccountRow): InvestorAccount => ({
  id: r.user_id,
  login: r.login,
  displayName: r.display_name,
  note: r.note,
  closedAt: r.closed_at,
  createdAt: r.created_at,
  insiderOf: (r.insider_of ?? []).map(String),
  publicRanking: r.public_ranking === true,
  companyProfileId: r.company_profile_id == null ? null : String(r.company_profile_id),
  frozen:
    r.frozen_at && r.freeze_reason
      ? { reason: r.freeze_reason, note: r.freeze_note ?? null, since: r.frozen_at }
      : null,
});

export const movementOf = (r: MovementRow): CashMovement => ({
  id: String(r.id),
  accountId: r.account_id,
  kind: r.kind,
  amount: Number(r.amount),
  status: r.status,
  note: r.note,
  requestedAt: r.requested_at,
  settledAt: r.settled_at,
  transferId: r.transfer_id == null ? null : String(r.transfer_id),
});

export interface SessionRow {
  id: number;
  opened_on: string;
  closed_on: string | null;
  report_date: string | null;
  status: MarketSession["status"];
  prices: {
    company_id: number | string;
    shares: number;
    reference: number;
    premium: number;
    price: number;
    buy: number;
    sell: number;
    demand: number;
    supply: number;
    volume?: number;
  }[];
}

export const sessionOf = (r: SessionRow): MarketSession => ({
  id: String(r.id),
  openedOn: r.opened_on,
  closedOn: r.closed_on,
  reportDate: r.report_date,
  status: r.status,
  prices: (r.prices ?? []).map((p) => ({
    companyId: String(p.company_id),
    shares: Number(p.shares),
    reference: Number(p.reference),
    premium: Number(p.premium),
    price: Number(p.price),
    buy: Number(p.buy),
    sell: Number(p.sell),
    demand: Number(p.demand),
    supply: Number(p.supply),
    volume: Number(p.volume ?? 0),
  })),
});

export interface OrderRow {
  id: number;
  session_id: number;
  account_id: string;
  company_id: number;
  side: MarketOrder["side"];
  quantity: number;
  limit_price: number | string;
  reserved: number;
  status: MarketOrder["status"];
  filled_quantity: number;
  fill_price: number | string | null;
  reason: string | null;
  created_at: string;
  closed_at: string | null;
  sessions_left?: number | null;
  fees_paid?: number | null;
  offer_id?: number | null;
}

export const orderOf = (r: OrderRow): MarketOrder => ({
  id: String(r.id),
  sessionId: String(r.session_id),
  accountId: r.account_id,
  companyId: String(r.company_id),
  side: r.side,
  quantity: Number(r.quantity),
  limitPrice: Number(r.limit_price),
  reserved: Number(r.reserved),
  status: r.status,
  filledQuantity: Number(r.filled_quantity),
  fillPrice: r.fill_price === null ? null : Number(r.fill_price),
  reason: r.reason,
  createdAt: r.created_at,
  closedAt: r.closed_at,
  sessionsLeft: Number(r.sessions_left ?? 1),
  feesPaid: Number(r.fees_paid ?? 0),
  offerId: r.offer_id == null ? null : String(r.offer_id),
});

export interface TradeRow {
  id: number;
  session_id: number;
  order_id: number | null;
  offer_id?: number | null;
  account_id: string;
  company_id: number;
  side: MarketTrade["side"];
  quantity: number;
  price: number | string;
  amount: number;
  commission: number;
  created_at: string;
  buyback?: boolean | null;
}

export const tradeOf = (r: TradeRow): MarketTrade => ({
  id: String(r.id),
  sessionId: String(r.session_id),
  orderId: r.order_id == null ? null : String(r.order_id),
  offerId: r.offer_id == null ? null : String(r.offer_id),
  accountId: r.account_id,
  companyId: String(r.company_id),
  side: r.side,
  quantity: Number(r.quantity),
  price: Number(r.price),
  amount: Number(r.amount),
  commission: Number(r.commission),
  createdAt: r.created_at,
  buyback: r.buyback === true,
});

export interface OfferRow {
  id: number;
  kind: MarketOffer["kind"] | null;
  company_id: number;
  account_id: string;
  session_id: number;
  shares_offered: number;
  price: number | string;
  status: MarketOffer["status"];
  allocated: number;
  proceeds: number;
  note: string | null;
  created_at: string;
}

export const offerOf = (r: OfferRow): MarketOffer => ({
  id: String(r.id),
  kind: r.kind ?? "sale",
  companyId: String(r.company_id),
  accountId: r.account_id,
  sessionId: String(r.session_id),
  sharesOffered: Number(r.shares_offered),
  price: Number(r.price),
  status: r.status,
  allocated: Number(r.allocated),
  proceeds: Number(r.proceeds),
  note: r.note,
  createdAt: r.created_at,
});

export interface IssueRow {
  id: number;
  company_id: number;
  account_id: string;
  quantity: number;
  reason: ShareIssue["reason"];
  created_at: string;
}

export const issueOf = (r: IssueRow): ShareIssue => ({
  id: String(r.id),
  companyId: String(r.company_id),
  accountId: r.account_id,
  quantity: Number(r.quantity),
  reason: r.reason,
  createdAt: r.created_at,
});

export interface PolicyRow {
  id: number;
  company_id: number;
  decided_on: string;
  policy: DividendPolicy["policy"];
  note: string | null;
}

export const policyOf = (r: PolicyRow): DividendPolicy => ({
  id: String(r.id),
  companyId: String(r.company_id),
  decidedOn: r.decided_on,
  policy: r.policy,
  note: r.note,
});

export interface TransferRow {
  id: number;
  from_account: string;
  to_account: string;
  company_id: number | null;
  quantity: number | null;
  amount: number | null;
  reason: AccountTransfer["reason"];
  note: string | null;
  created_at: string;
}

export const transferOf = (r: TransferRow): AccountTransfer => ({
  id: String(r.id),
  fromAccount: r.from_account,
  toAccount: r.to_account,
  companyId: r.company_id == null ? null : String(r.company_id),
  quantity: r.quantity == null ? null : Number(r.quantity),
  amount: r.amount == null ? null : Number(r.amount),
  reason: r.reason,
  note: r.note,
  createdAt: r.created_at,
});

export interface DividendRow {
  id: number;
  company_id: number;
  account_id: string;
  session_id: number;
  per_share: number | string;
  status: Dividend["status"];
  shares: number;
  total: number;
  note: string | null;
  reason: string | null;
  paid_on: string | null;
  created_at: string;
}

export const dividendOf = (r: DividendRow): Dividend => ({
  id: String(r.id),
  companyId: String(r.company_id),
  accountId: r.account_id,
  sessionId: String(r.session_id),
  perShare: Number(r.per_share),
  status: r.status,
  shares: Number(r.shares),
  total: Number(r.total),
  note: r.note,
  reason: r.reason,
  paidOn: r.paid_on,
  createdAt: r.created_at,
});

export interface PaymentRow {
  id: number;
  dividend_id: number;
  account_id: string;
  shares: number;
  amount: number;
  created_at: string;
}

export const paymentOf = (r: PaymentRow): DividendPayment => ({
  id: String(r.id),
  dividendId: String(r.dividend_id),
  accountId: r.account_id,
  shares: Number(r.shares),
  amount: Number(r.amount),
  createdAt: r.created_at,
});

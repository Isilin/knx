import { signIn, signOut } from "@isilin/dc-auth-client/browser";
import { cleanMarketEvent, normalizeDataset } from "../domain/mutations.ts";
import { VALUATION_METHOD } from "../domain/valuation.ts";
import {
  accountOf,
  dividendOf,
  issueOf,
  movementOf,
  offerOf,
  orderOf,
  paymentOf,
  policyOf,
  sessionOf,
  tradeOf,
  transferOf,
  type AccountRow,
  type DividendRow,
  type IssueRow,
  type MovementRow,
  type OfferRow,
  type OrderRow,
  type PaymentRow,
  type PolicyRow,
  type SessionRow,
  type TradeRow,
  type TransferRow,
} from "./rows.ts";
import type {
  ApiKey,
  CreatedApiKey,
  DataSource,
  PendingSnapshot,
  ResolvedRows,
  Session,
} from "./source.ts";

/** A refusal of the API: its status, the message (often written by the SQL), the Postgres code. */
class ApiError extends Error {
  readonly status: number;
  readonly code: string | undefined;

  constructor(status: number, message: string, code: string | undefined) {
    super(message);
    this.name = "ApiError";
    this.status = status;
    this.code = code;
  }
}

/** Calls the API (same origin: the session cookie goes along). 204 resolves to undefined. */
async function request<T>(method: string, path: string, body?: unknown): Promise<T> {
  const init: RequestInit =
    body === undefined
      ? { method }
      : body instanceof Blob
        ? { method, headers: { "Content-Type": body.type || "image/webp" }, body }
        : { method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) };
  let response: Response;
  try {
    response = await fetch(`/api${path}`, init);
  } catch {
    throw new ApiError(0, "KNX injoignable : vérifiez la connexion, puis réessayez.", undefined);
  }
  if (response.status === 204) return undefined as T;
  const data = (await response.json().catch(() => null)) as
    | (T & { error?: undefined })
    | { error?: string; code?: string }
    | null;
  if (!response.ok) {
    const failure = (data ?? {}) as { error?: string; code?: string };
    throw new ApiError(response.status, failure.error ?? `erreur ${response.status}`, failure.code);
  }
  return data as T;
}

const get = <T>(path: string) => request<T>("GET", path);
const post = <T = void>(path: string, body?: unknown) => request<T>("POST", path, body ?? {});
const put = (path: string, body: unknown) => request<void>("PUT", path, body);
const patch = (path: string, body: unknown) => request<void>("PATCH", path, body);
const remove = (path: string) => request<void>("DELETE", path);

const messageOf = (error: unknown) => (error instanceof Error ? error.message : String(error));

/** Write errors, said in the operator's terms. */
function writeMessage(error: unknown, duplicate?: string): Error {
  if (!(error instanceof ApiError)) return new Error(messageOf(error));
  if (error.code === "23505" && duplicate) return new Error(duplicate);
  if (error.status === 401) return new Error("session expirée : reconnectez-vous.");
  if (error.code === "42501" || error.status === 403)
    return new Error("modification réservée aux opérateurs.");
  return new Error(error.message);
}

/** Runs a write, translating its refusal. */
async function write(work: Promise<unknown>, duplicate?: string): Promise<void> {
  try {
    await work;
  } catch (error) {
    throw writeMessage(error, duplicate);
  }
}

/** Runs a call whose refusal the database already words for the operator. */
async function raw<T>(work: Promise<T>): Promise<T> {
  try {
    return await work;
  } catch (error) {
    throw new Error(messageOf(error));
  }
}

/** A read, with its failure named. */
async function read<T>(work: Promise<T>, what: string): Promise<T> {
  try {
    return await work;
  } catch (error) {
    throw new Error(`Lecture ${what} impossible : ${messageOf(error)}`);
  }
}

/** A resolved report row, as the publication routes read it. */
function rowPayload(r: ResolvedRows["rows"][number]) {
  return {
    companyId: r.companyId,
    profileId: r.profileId ?? null,
    name: r.name,
    rank: r.rank,
    chiffre: r.chiffre,
    capital: r.capital,
    employees: r.employees,
  };
}

interface LoadReply {
  dataset: object;
  valuationSettings: {
    id: number;
    published_on: string;
    method: string;
    params: Record<string, number>;
    note: string | null;
  }[];
  securityOperations: {
    id: number;
    company_id: number;
    occurred_on: string;
    kind: string;
    shares: number | null;
    ratio: number | null;
    note: string | null;
  }[];
  balanceSheets: {
    id: number;
    company_id: number;
    stated_on: string;
    land: number | null;
    building: number | null;
    fittings: number | null;
    stock: number | null;
    source: string;
    note: string | null;
  }[];
  wageFigures: {
    id: number;
    company_id: number;
    stated_on: string;
    wage: number;
    source: string;
    note: string | null;
  }[];
}

interface RankingRow {
  rank_key: string;
  display_name: string;
  invested: number;
  cash: number;
  positions: { company_id: number | string; quantity: number }[];
}

/** KNX's own API (/api): the server runs the SQL as the signed-in user, as Supabase did. */
export function createHttpSource(): DataSource {
  return {
    async load() {
      const reply = await read(get<LoadReply>("/load"), "des relevés");
      return normalizeDataset({
        ...reply.dataset,
        valuationSettings: reply.valuationSettings.map((r) => ({
          id: String(r.id),
          date: r.published_on,
          method: r.method,
          params: r.params,
          note: r.note,
        })),
        securityOperations: reply.securityOperations.map((r) => ({
          id: String(r.id),
          companyId: String(r.company_id),
          date: r.occurred_on,
          kind: r.kind,
          shares: r.shares,
          ratio: r.ratio,
          note: r.note,
        })),
        balanceSheets: reply.balanceSheets.map((r) => ({
          id: String(r.id),
          companyId: String(r.company_id),
          date: r.stated_on,
          land: r.land,
          building: r.building,
          fittings: r.fittings,
          stock: r.stock,
          source: r.source,
          note: r.note,
        })),
        wageFigures: reply.wageFigures.map((r) => ({
          id: String(r.id),
          companyId: String(r.company_id),
          date: r.stated_on,
          wage: r.wage,
          source: r.source,
          note: r.note,
        })),
      } as Parameters<typeof normalizeDataset>[0]);
    },
    async publish(request) {
      await raw(
        post("/reports/publish", {
          date: request.date,
          source: request.source,
          rows: request.rows.map(rowPayload),
          closures: request.closures,
          replace: request.replace,
        }),
      );
    },
    async withdrawSnapshot(date) {
      await raw(post("/reports/withdraw", { date }));
    },
    async updateCompany(id, change) {
      if (change.creationOverride === undefined) return;
      await write(patch(`/companies/${id}`, { creationOverride: change.creationOverride }));
    },
    async updateProfile(id, change) {
      await write(
        patch(`/profiles/${id}`, {
          sector: change.sector,
          district: change.district,
          hidden: change.hidden,
        }),
      );
    },
    async setMemberships(profileId, periods) {
      try {
        await put(`/profiles/${profileId}/memberships`, {
          periods: periods.map((m) => ({
            consortiumId: m.consortiumId,
            joinedOn: m.joinedOn,
            leftOn: m.leftOn,
          })),
        });
      } catch (error) {
        if (error instanceof ApiError && error.code === "23P01")
          throw new Error(
            "deux périodes se chevauchent : une corporation n'appartient qu'à un consortium à la fois.",
          );
        throw writeMessage(error);
      }
    },
    async setLogo(id, logo) {
      await write(
        logo ? request("PUT", `/profiles/${id}/logo`, logo) : remove(`/profiles/${id}/logo`),
      );
    },
    async saveConsortium({ id, name, color }) {
      const values = { name: name.trim(), color };
      const duplicate = `un consortium s'appelle déjà « ${values.name} »`;
      await write(
        id === null ? post("/consortiums", values) : put(`/consortiums/${id}`, values),
        duplicate,
      );
    },
    async deleteConsortium(id) {
      await write(remove(`/consortiums/${id}`));
    },
    async saveEvent({ id, companyId, date, kind, details, note }) {
      const values = { companyId, date, kind, details, note };
      await write(
        id === null ? post("/company-events", values) : put(`/company-events/${id}`, values),
      );
    },
    async deleteEvent(id) {
      await write(remove(`/company-events/${id}`));
    },
    async saveMarketEvent(draft) {
      const { id, date, label, title, description, span } = cleanMarketEvent(draft);
      const values = { date, label, title, description, span };
      await write(
        id === null ? post("/market-events", values) : put(`/market-events/${id}`, values),
      );
    },
    async deleteMarketEvent(id) {
      await write(remove(`/market-events/${id}`));
    },
    async publishRating(draft) {
      await write(
        post("/ratings", {
          companyId: draft.companyId,
          date: draft.date,
          method: draft.method,
          category: draft.category,
          confidence: draft.confidence,
          outlook: draft.outlook,
          score: draft.score,
          axes: draft.axes,
          criteria: draft.criteria,
          inputs: draft.inputs,
          district: draft.district,
          rationale: draft.rationale,
        }),
        "une notation existe déjà à cette date : retirez-la d'abord",
      );
    },
    async deleteRating(id) {
      await write(remove(`/ratings/${id}`));
    },
    async publishValuationSettings(draft) {
      await write(
        post("/valuation-settings", {
          date: draft.date,
          method: VALUATION_METHOD,
          params: draft.params,
          note: draft.note,
        }),
      );
    },
    async saveSecurityOperation({ id, companyId, date, kind, shares, ratio, note }) {
      const values = { companyId, date, kind, shares, ratio, note };
      await write(
        id === null
          ? post("/security-operations", values)
          : put(`/security-operations/${id}`, values),
      );
    },
    async deleteSecurityOperation(id) {
      await write(remove(`/security-operations/${id}`));
    },
    async saveBalanceSheet({ id, companyId, date, land, building, fittings, stock, source, note }) {
      const values = { companyId, date, land, building, fittings, stock, source, note };
      await write(
        id === null ? post("/balance-sheets", values) : put(`/balance-sheets/${id}`, values),
      );
    },
    async deleteBalanceSheet(id) {
      await write(remove(`/balance-sheets/${id}`));
    },
    async saveWageFigure({ id, companyId, date, wage, source, note }) {
      const values = { companyId, date, wage, source, note };
      await write(id === null ? post("/wage-figures", values) : put(`/wage-figures/${id}`, values));
    },
    async deleteWageFigure(id) {
      await write(remove(`/wage-figures/${id}`));
    },

    async session(): Promise<Session> {
      const me = await get<{
        user: { dreadcastId: string; name: string; isAdmin: boolean } | null;
        investor: AccountRow | null;
      }>("/auth/me");
      if (!me.user) return { state: "anonymous" };
      return {
        state: "signed-in",
        dreadcastId: me.user.dreadcastId,
        name: me.user.name,
        isAdmin: me.user.isAdmin,
        investor: me.investor ? accountOf(me.investor) : null,
      };
    },
    signIn(returnTo) {
      signIn(returnTo);
    },
    async signOut() {
      await signOut();
    },

    async cashMovements() {
      const rows = await read(get<MovementRow[]>("/cash/movements"), "des mouvements");
      return rows.map(movementOf);
    },
    async requestWithdrawal(amount, note) {
      await write(post("/cash/withdrawals", { amount, note }));
    },
    async cancelWithdrawal(id) {
      await write(post(`/cash/withdrawals/${id}/cancel`));
    },
    async investorAccounts() {
      const rows = await read(get<AccountRow[]>("/accounts"), "des comptes");
      return rows.map(accountOf);
    },
    async recordDeposit(accountId, amount, note) {
      await write(post("/cash/deposits", { accountId, amount, note }));
    },
    async settleWithdrawal(id) {
      await write(post(`/cash/withdrawals/${id}/settle`));
    },
    async setInsiders(accountId, profileIds) {
      await write(put(`/accounts/${accountId}/insiders`, { profileIds }));
    },
    async marketSessions() {
      const rows = await read(get<SessionRow[]>("/market/sessions"), "des séances");
      return rows.map(sessionOf);
    },
    async marketOrders() {
      const rows = await read(get<OrderRow[]>("/market/orders"), "des ordres");
      return rows.map(orderOf);
    },
    async marketTrades() {
      const rows = await read(get<TradeRow[]>("/market/trades"), "des exécutions");
      return rows.map(tradeOf);
    },
    async placeOrder({ companyId, side, quantity, limit, sessions }) {
      await write(post("/market/orders", { companyId, side, quantity, limit, sessions }));
    },
    async setPublicRanking(value) {
      await write(put("/market/ranking/visibility", { value }));
    },
    async publicRanking() {
      const rows = await read(get<RankingRow[]>("/market/ranking"), "du classement");
      return rows.map((r) => ({
        key: r.rank_key,
        displayName: r.display_name,
        invested: Number(r.invested),
        cash: Number(r.cash),
        positions: (r.positions ?? []).map((p) => ({
          companyId: String(p.company_id),
          quantity: Number(p.quantity),
        })),
      }));
    },
    async cancelOrder(id) {
      await write(post(`/market/orders/${id}/cancel`));
    },
    async openSession(date) {
      await write(post("/market/sessions", { date }));
    },
    async closeSession(sessionId, reportDate, references, params) {
      await write(post(`/market/sessions/${sessionId}/close`, { reportDate, references, params }));
    },
    async marketOffers() {
      const rows = await read(get<OfferRow[]>("/market/offers"), "des offres");
      return rows.map(offerOf);
    },
    async shareIssues() {
      const rows = await read(get<IssueRow[]>("/market/share-issues"), "des titres émis");
      return rows.map(issueOf);
    },
    async createOffer({ companyId, kind, shares, price, note }) {
      await write(post("/market/offers", { companyId, kind, shares, price, note }));
    },
    async cancelOffer(id) {
      await write(post(`/market/offers/${id}/cancel`));
    },
    async subscribe(offerId, quantity) {
      await write(post(`/market/offers/${offerId}/subscribe`, { quantity }));
    },
    async dividendPolicies() {
      const rows = await read(
        get<PolicyRow[]>("/dividends/policies"),
        "des politiques de distribution",
      );
      return rows.map(policyOf);
    },
    async saveDividendPolicy({ companyId, decidedOn, policy, note }) {
      await write(post("/dividend-policies", { companyId, decidedOn, policy, note }));
    },
    async deleteDividendPolicy(id) {
      await write(remove(`/dividend-policies/${id}`));
    },
    async dividends() {
      const rows = await read(get<DividendRow[]>("/dividends"), "des dividendes");
      return rows.map(dividendOf);
    },
    async dividendPayments() {
      const rows = await read(get<PaymentRow[]>("/dividends/payments"), "des dividendes reçus");
      return rows.map(paymentOf);
    },
    async declareDividend({ companyId, perShare, note }) {
      await write(post("/dividends", { companyId, perShare, note }));
    },
    async cancelDividend(id, reason) {
      await write(post(`/dividends/${id}/cancel`, { reason }));
    },
    async freezeAccount(accountId, reason, note) {
      await write(post(`/accounts/${accountId}/freeze`, { reason, note }));
    },
    async unfreezeAccount(accountId, outcome) {
      await write(post(`/accounts/${accountId}/unfreeze`, { outcome }));
    },
    async accountTransfers() {
      const rows = await read(get<TransferRow[]>("/accounts/transfers"), "des transmissions");
      return rows.map(transferOf);
    },
    async transferHoldings(draft) {
      await write(post("/accounts/transfers", draft));
    },
    async sellForAccount({ accountId, companyId, quantity, limit, sessions }) {
      await write(post(`/accounts/${accountId}/sell`, { companyId, quantity, limit, sessions }));
    },
    async buybackShares({ accountId, companyId, quantity, price }) {
      await write(post(`/accounts/${accountId}/buyback`, { companyId, quantity, price }));
    },
    async closeAccount(accountId, outcome) {
      await write(post(`/accounts/${accountId}/close`, { outcome }));
    },

    async pending() {
      return read(get<PendingSnapshot[]>("/reports/pending"), "des envois en attente");
    },
    async publishPending(id, resolved) {
      await raw(
        post(`/reports/pending/${id}/publish`, {
          rows: resolved.rows.map(rowPayload),
          closures: resolved.closures,
        }),
      );
    },
    async rejectPending(id) {
      await raw(post(`/reports/pending/${id}/reject`));
    },
    async apiKeys() {
      return read(get<ApiKey[]>("/api-keys"), "des clés");
    },
    async createApiKey(name) {
      return raw(post<CreatedApiKey>("/api-keys", { name }));
    },
    async revokeApiKey(id) {
      await raw(post(`/api-keys/${id}/revoke`));
    },
  };
}

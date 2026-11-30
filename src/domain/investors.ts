/**
 * Investor accounts of the KNX market: a player's account, known by their character's id, and the
 * real Dreadcast credits it holds. The player pays the operator in the game, the operator records
 * the deposit; a withdrawal is requested on the site, paid in the game, then settled.
 */

export interface InvestorAccount {
  /** The account (auth.users id); one per dc-auth identity. */
  id: string;
  /** The character's Dreadcast id (five digits), its dc-auth login. */
  login: string;
  /** The character's name. */
  displayName: string;
  note: string | null;
  closedAt: string | null;
  createdAt: string;
  /** Pages (company profiles) the player is declared an insider of: no trading their shares. */
  insiderOf: string[];
  /** The player chose to appear in the public ranking. */
  publicRanking: boolean;
  /** Set for a corporation's own account: the page it belongs to. */
  companyProfileId: string | null;
  /** Set while the account is frozen (a succession, a seizure). */
  frozen: AccountFreeze | null;
}

/** Why an account is frozen: its holder died, or the DAI seized it. */
export type FreezeReason = "succession" | "seizure";

export const FREEZE_INFO: Record<FreezeReason, { label: string; help: string }> = {
  succession: {
    label: "Succession",
    help: "Le personnage est mort : le compte attend la décision RP (héritiers, vente au marché, rachat par la corporation, confiscation).",
  },
  seizure: {
    label: "Saisie de la DAI",
    help: "La DAI enquête : le compte est figé jusqu'à la levée du gel ou une confiscation.",
  },
};

export interface AccountFreeze {
  reason: FreezeReason;
  note: string | null;
  /** When the account was frozen. */
  since: string;
}

export type CashKind = "deposit" | "withdrawal";
export type CashStatus = "requested" | "done" | "cancelled";

export interface CashMovement {
  id: string;
  accountId: string;
  kind: CashKind;
  /** Credits, always positive: the kind says which way. */
  amount: number;
  status: CashStatus;
  note: string | null;
  requestedAt: string;
  settledAt: string | null;
  /** Set when the movement is one side of a transmission from a frozen account. */
  transferId?: string | null;
}

export const CASH_KIND_LABELS: Record<CashKind, string> = {
  deposit: "Dépôt",
  withdrawal: "Retrait",
};

export const CASH_STATUS_LABELS: Record<CashStatus, string> = {
  requested: "en attente",
  done: "réglé",
  cancelled: "annulé",
};

/** Largest amount of one movement, as the database checks it. */
export const MAX_MOVEMENT = 1_000_000_000_000;
/** Balance of an account: settled credits, withdrawals awaiting payment, and what is free. */
export function cashBalance(movements: readonly CashMovement[]): {
  balance: number;
  pending: number;
  available: number;
} {
  let balance = 0;
  let pending = 0;
  for (const m of movements) {
    if (m.status === "done") balance += m.kind === "deposit" ? m.amount : -m.amount;
    else if (m.status === "requested" && m.kind === "withdrawal") pending += m.amount;
  }
  return { balance, pending, available: balance - pending };
}

/** An amount typed by hand: `1 500 000`, `1.500.000`, `1500000`. Null when not a whole amount. */
export function parseCredits(text: string): number | null {
  const cleaned = text.replace(/[\s.  '¢]/g, "");
  if (!/^\d+$/.test(cleaned)) return null;
  const value = Number(cleaned);
  return Number.isSafeInteger(value) && value >= 1 && value <= MAX_MOVEMENT ? value : null;
}

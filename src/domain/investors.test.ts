import { describe, expect, it } from "vite-plus/test";
import { cashBalance, parseCredits, type CashMovement } from "./investors.ts";

let seq = 0;
const move = (o: Pick<CashMovement, "kind" | "amount" | "status">): CashMovement => ({
  id: String(++seq),
  accountId: "a",
  note: null,
  requestedAt: "2026-11-15T10:00:00Z",
  settledAt: null,
  ...o,
});

describe("investor accounts", () => {
  it("counts settled credits and holds pending withdrawals", () => {
    const balance = cashBalance([
      move({ kind: "deposit", amount: 5_000_000, status: "done" }),
      move({ kind: "withdrawal", amount: 1_000_000, status: "done" }),
      move({ kind: "withdrawal", amount: 500_000, status: "requested" }),
      move({ kind: "withdrawal", amount: 9_000_000, status: "cancelled" }),
    ]);
    expect(balance).toEqual({ balance: 4_000_000, pending: 500_000, available: 3_500_000 });
  });

  it("reads amounts typed by hand", () => {
    expect(parseCredits("1 500 000")).toBe(1_500_000);
    expect(parseCredits("1.500.000 ¢")).toBe(1_500_000);
    expect(parseCredits("0")).toBeNull();
    expect(parseCredits("12,5")).toBeNull();
    expect(parseCredits("")).toBeNull();
  });
});

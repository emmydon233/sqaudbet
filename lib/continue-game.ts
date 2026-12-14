/** Pure helpers for the dashboard "Continue Your Game" section (unit-tested). */
export const UNFINISHED_STATUSES = ["lobby", "waiting", "ready", "in_progress"] as const;
export const FINISHED_STATUSES = ["completed", "cancelled", "refunded", "settled"] as const;

export type ContinueMatch = {
  id: string;
  player1_id: string;
  player2_id: string;
  game: string;
  status: string;
  stake_amount: number;
};

export function isContinuableGame(game: string): "Whot" | "Pool" | null {
  const g = String(game ?? "").toLowerCase();
  if (g.includes("whot")) return "Whot";
  if (g.includes("pool")) return "Pool"; // Ludo is intentionally excluded: it is Coming Soon.
  return null;
}

export function isUnfinished(status: string): boolean {
  return (UNFINISHED_STATUSES as readonly string[]).includes(String(status ?? "").toLowerCase());
}

export function statusLabel(status: string): string {
  switch (String(status ?? "").toLowerCase()) {
    case "lobby":
    case "waiting": return "Waiting in lobby";
    case "ready": return "Waiting for both players to be ready";
    case "in_progress": return "Game in progress";
    case "completed": return "Finished";
    case "cancelled": return "Cancelled";
    default: return status;
  }
}

/** The ONLY destination is the existing match: no new match, no new stake. */
export function continueHref(matchId: string): string {
  return `/match/${encodeURIComponent(matchId)}`;
}

export function resultLabel(
  status: string,
  userId: string,
  winnerId: string | null | undefined,
  endReason: string | null | undefined
): string {
  const s = String(status ?? "").toLowerCase();
  if (endReason === "both_disconnected_refund" || endReason === "draw_exhaustion" || s === "cancelled") {
    return "Stakes refunded";
  }
  if (winnerId) return winnerId === userId ? "You won" : "You lost";
  return "Finished";
}

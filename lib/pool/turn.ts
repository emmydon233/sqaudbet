import { TURN_SECONDS, applyTurnTimeout, initialPoolState } from "./authoritative";
import { isPoolPaused } from "./pause";

const GRACE_MS = 1000;

export type ExpireResult =
  | { expired: true; stateVersion: number }
  | { expired: false; reason: "no_session" | "settled" | "paused" | "no_timer" | "not_due" | "game_over" | "conflict" | "error" };

/**
 * Server-side turn expiry. Decides ONLY from the database state and the server clock: if the active
 * player's 90 s turn has run out, the turn passes to the opponent through the same versioned commit RPC
 * every shot uses (so a late shot and an expiry racing each other can never both succeed).
 * Called by the heartbeat route (every few seconds while anyone is connected) and by the scheduled
 * sweep route, so no browser has to ask for it. Touches no wallet, stake or settlement code.
 */
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export async function expireDueTurn(db: any, matchId: string): Promise<ExpireResult> {
  try {
    const { data: session } = await db
      .from("pool_game_sessions")
      .select("game_state,state_version,settlement_status,started_at,disconnect_deadline,player1_disconnected_at,player2_disconnected_at")
      .eq("match_id", matchId)
      .maybeSingle();
    if (!session) return { expired: false, reason: "no_session" };
    if (session.settlement_status !== "pending") return { expired: false, reason: "settled" };
    if (isPoolPaused(session)) return { expired: false, reason: "paused" };

    const version = Number(session.state_version ?? 0);
    const stored = (session.game_state ?? {}) as { snapshot?: unknown; current_player_id?: string };
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const state = (stored.snapshot ?? initialPoolState()) as any;
    if (state.gameOver) return { expired: false, reason: "game_over" };

    let startedAt = Number(state.turnStartedAt);
    if (!Number.isFinite(startedAt) || startedAt <= 0) {
      startedAt = version === 0 && session.started_at ? Date.parse(session.started_at) : NaN;
    }
    if (!Number.isFinite(startedAt)) return { expired: false, reason: "no_timer" };
    const now = Date.now();
    if (now < startedAt + TURN_SECONDS * 1000 + GRACE_MS) return { expired: false, reason: "not_due" };

    const { data: match } = await db.from("matches").select("player1_id,player2_id,status").eq("id", matchId).maybeSingle();
    if (!match || match.status !== "in_progress") return { expired: false, reason: "settled" };

    const timedOutPlayerId = stored.current_player_id ?? match.player1_id;
    // eslint-disable-next-line @typescript-eslint/no-explicit-any
    const snapshot = applyTurnTimeout(state) as any;
    snapshot.turnStartedAt = now;
    const nextPlayerId = snapshot.currentPlayer === 0 ? match.player1_id : match.player2_id;

    const { data: committed, error } = await db.rpc("pool_commit_authoritative_shot", {
      p_match_id: matchId,
      p_user_id: timedOutPlayerId,
      p_expected_version: version,
      p_snapshot: snapshot,
      p_next_player_id: nextPlayerId,
      p_game_over: false,
      p_winner_id: null,
      p_shot_meta: { timeout: true, auto: true, startSnapshot: state, stateVersion: version + 1 },
    });
    if (error) return { expired: false, reason: "error" };
    if (!committed?.success) return { expired: false, reason: "conflict" };
    return { expired: true, stateVersion: Number(committed.stateVersion) };
  } catch (error) {
    console.error("expireDueTurn failed:", error);
    return { expired: false, reason: "error" };
  }
}

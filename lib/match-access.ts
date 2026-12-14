export const ACCESS_DENIED_MESSAGE = "Please connect with a registered user to play.";

export type MatchAccessResult =
  | { ok: true }
  | { ok: false; status: 403 | 404 | 409; error: string };

const GAME_ALIASES: Record<string, string> = {
  "8-ball pool": "8-ball pool",
  whot: "whot",
};

/**
 * Server-side gate for every real-money match API (Pool and Whot).
 * Requires: a real match row, that game type, two distinct players, the caller being one of them,
 * an existing ACCEPTED challenge for the same game linking exactly those two players, and
 * (optionally) an allowed match status. Opening a match URL directly grants nothing by itself.
 * Every access failure returns the same user-facing message so nothing about other matches leaks.
 */
export async function checkMatchAccess(
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  db: any,
  matchId: string,
  userId: string,
  game: "8-ball pool" | "whot",
  allowedStatuses?: string[]
): Promise<MatchAccessResult> {
  const denied = (status: 403 | 404 | 409): MatchAccessResult => ({ ok: false, status, error: ACCESS_DENIED_MESSAGE });

  if (!matchId || !userId) return denied(403);

  const { data: match, error: matchError } = await db
    .from("matches")
    .select("id,challenge_id,player1_id,player2_id,game,status")
    .eq("id", matchId)
    .maybeSingle();
  if (matchError || !match) return denied(404);

  const matchGame = String(match.game ?? "").trim().toLowerCase();
  if ((GAME_ALIASES[matchGame] ?? matchGame) !== game) return denied(409);

  const { player1_id: p1, player2_id: p2 } = match;
  if (!p1 || !p2 || p1 === p2) return denied(403);
  if (userId !== p1 && userId !== p2) return denied(403);
  if (!match.challenge_id) return denied(409);

  const { data: challenge, error: challengeError } = await db
    .from("challenges")
    .select("id,status,game,sender_id,recipient_id")
    .eq("id", match.challenge_id)
    .maybeSingle();
  if (
    challengeError ||
    !challenge ||
    String(challenge.status ?? "").trim().toLowerCase() !== "accepted" ||
    String(challenge.game ?? "").trim().toLowerCase() !== game
  ) {
    return denied(409);
  }

  const samePlayers =
    (challenge.sender_id === p1 && challenge.recipient_id === p2) ||
    (challenge.sender_id === p2 && challenge.recipient_id === p1);
  if (!samePlayers) return denied(403);

  if (allowedStatuses) {
    const status = String(match.status ?? "").trim().toLowerCase();
    if (!allowedStatuses.map((s) => s.toLowerCase()).includes(status)) {
      return { ok: false, status: 409, error: "This match is not active." };
    }
  }
  return { ok: true };
}

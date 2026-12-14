import { checkMatchAccess, type MatchAccessResult } from "../match-access";

type AccessResult = MatchAccessResult;

/**
 * Pool gate: authenticated participant + valid accepted 8-ball Pool challenge + allowed status.
 * Shares the exact rules (and the "Please connect with a registered user to play." message)
 * used by the Whot routes via lib/match-access.ts.
 */
export async function checkPoolAccess(
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  db: any,
  matchId: string,
  userId: string,
  allowedStatuses: string[]
): Promise<AccessResult> {
  return checkMatchAccess(db, matchId, userId, "8-ball pool", allowedStatuses);
}

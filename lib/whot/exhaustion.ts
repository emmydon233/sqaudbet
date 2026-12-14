/**
 * Whot exhausted draw pile guard (pure, unit-tested).
 * The game state keeps the draw pile in `deck`. When it is empty, drawing or using the market must
 * NEVER be attempted, because that is the path that produced a fresh six-card pile. The action route
 * instead calls the existing server-side `whot_resolve_exhaustion`, which reveals each player's highest
 * card (higher loses, equal = tie/refund) and settles exactly once.
 */
export function isDrawPileExhausted(gameState: unknown): boolean {
  const deck = (gameState as { deck?: unknown } | null | undefined)?.deck;
  return Array.isArray(deck) && deck.length === 0;
}

export function isDrawLikeAction(action: unknown): action is "draw" | "market" {
  return action === "draw" || action === "market";
}

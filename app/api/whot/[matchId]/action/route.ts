import { NextRequest, NextResponse } from "next/server";
import { createSupabaseAdmin } from "@/utils/supabase/server-admin";
import { checkMatchAccess } from "@/lib/match-access";
import { isDrawLikeAction, isDrawPileExhausted } from "@/lib/whot/exhaustion";

export async function POST(
  request: NextRequest,
  context: { params: Promise<{ matchId: string }> }
) {
  try {
    const { matchId } = await context.params;

    const authorization = request.headers.get("authorization");
    const token = authorization?.startsWith("Bearer ")
      ? authorization.slice(7)
      : null;

    if (!token) {
      return NextResponse.json(
        { success: false, error: "You must log in first" },
        { status: 401 }
      );
    }

    const db = createSupabaseAdmin();

    const { data: authData, error: authError } =
      await db.auth.getUser(token);

    if (authError || !authData.user) {
      return NextResponse.json(
        { success: false, error: "Invalid or expired session" },
        { status: 401 }
      );
    }

    const body = await request.json();
    const action = body.action;
    const cardId = body.cardId ?? null;
    const chosenShape = body.chosenShape ?? null;
    const userId = authData.user.id;

    const whotAccess = await checkMatchAccess(db, matchId, userId, "whot");
    if (!whotAccess.ok) {
      return NextResponse.json({ success: false, error: whotAccess.error }, { status: whotAccess.status });
    }

    if (!["play", "draw", "pass", "choose_shape", "market"].includes(action)) {
      return NextResponse.json(
        { success: false, error: "Invalid game action" },
        { status: 400 }
      );
    }

    if (
      action === "play" &&
      (!Number.isInteger(cardId) || cardId <= 0)
    ) {
      return NextResponse.json(
        { success: false, error: "A valid card ID is required" },
        { status: 400 }
      );
    }

    if (
      action === "choose_shape" &&
      !["Circle", "Triangle", "Cross", "Square", "Star"].includes(chosenShape)
    ) {
      return NextResponse.json(
        { success: false, error: "Invalid shape selection" },
        { status: 400 }
      );
    }

    // Resolve an expired reconnect deadline before accepting any move. The SQL
    // function locks the match/session and makes the forfeit/refund idempotent.
    const { data: disconnectResult, error: disconnectError } = await db.rpc("whot_resolve_disconnect", {
      p_match_id: matchId, p_user_id: userId,
    });
    if (disconnectError) {
      console.error("Whot disconnect resolution error:", disconnectError);
      return NextResponse.json({ success: false, error: "Could not verify match presence" }, { status: 500 });
    }
    if (disconnectResult?.settled) {
      return NextResponse.json({ success: false, settled: true, ...disconnectResult, error: "This match has been settled." }, { status: 409 });
    }

    // PAUSE: while either player is disconnected (server-recorded disconnect time) the whole match is frozen for BOTH
    // players. Every game action - play, draw, pass, choose shape, market - is refused here, so bypassing the
    // disabled buttons (manual API calls, stale tabs, duplicate requests) changes nothing.
    {
      const { data: presence, error: presenceError } = await db
        .from("whot_game_sessions")
        .select("settlement_status, player1_disconnected_at, player2_disconnected_at")
        .eq("match_id", matchId)
        .maybeSingle();
      if (presenceError) {
        console.error("Whot pause check error:", presenceError);
        return NextResponse.json({ success: false, error: "Could not process your move" }, { status: 500 });
      }
      if (presence && presence.settlement_status === "pending" && (presence.player1_disconnected_at || presence.player2_disconnected_at)) {
        return NextResponse.json(
          { success: false, paused: true, error: "The game is paused because a player disconnected. Play resumes when they are back." },
          { status: 423 }
        );
      }
    }

    // EXHAUSTED DRAW PILE: if the pile is already empty, never call the draw/market functions (they must not
    // create another pile). Resolve through the existing server-side exhaustion rule instead; it settles once.
    if (isDrawLikeAction(action)) {
      const { data: pileSession, error: pileError } = await db
        .from("whot_game_sessions")
        .select("game_state, settlement_status")
        .eq("match_id", matchId)
        .maybeSingle();
      if (pileError) {
        console.error("Whot pile check error:", pileError);
        return NextResponse.json({ success: false, error: "Could not process your move" }, { status: 500 });
      }
      if (pileSession && pileSession.settlement_status === "pending" && isDrawPileExhausted(pileSession.game_state)) {
        const { data: exhausted, error: exhaustedError } = await db.rpc("whot_resolve_exhaustion", {
          p_match_id: matchId,
          p_user_id: userId,
          p_action: action,
        });
        if (exhaustedError) {
          console.error("Whot exhaustion resolution error:", exhaustedError);
          return NextResponse.json({ success: false, error: "Could not resolve the exhausted deck" }, { status: 500 });
        }
        return NextResponse.json(exhausted, { status: exhausted?.success ? 200 : 400 });
      }
    }

    const { data, error } =
      action === "market"
        ? await db.rpc("whot_market_draw", {
            p_match_id: matchId,
            p_user_id: userId,
          })
        : await db.rpc("whot_apply_action", {
            p_match_id: matchId,
            p_user_id: userId,
            p_action: action,
            p_card_id: cardId,
            p_chosen_shape: chosenShape,
          });

    if (error) {
      console.error("Whot action RPC error:", error);
      return NextResponse.json(
        { success: false, error: "Could not process your move" },
        { status: 500 }
      );
    }

    if (
      !data?.success &&
      (
        (action === "draw" && data?.error === "Not enough cards remain in the pile") ||
        (action === "market" && data?.error === "No cards remain in the market")
      )
    ) {
      const { data: exhaustionData, error: exhaustionError } =
        await db.rpc("whot_resolve_exhaustion", {
          p_match_id: matchId,
          p_user_id: userId,
          p_action: action,
        });

      if (exhaustionError) {
        console.error("Whot exhaustion resolution error:", exhaustionError);
        return NextResponse.json(
          { success: false, error: "Could not resolve the exhausted deck" },
          { status: 500 }
        );
      }

      if (exhaustionData?.success) {
        return NextResponse.json(exhaustionData);
      }
    }

    if (!data?.success) {
      return NextResponse.json(data, { status: 400 });
    }

    return NextResponse.json(data);
  } catch (error) {
    console.error("Whot action API error:", error);
    return NextResponse.json(
      { success: false, error: "Unexpected server error" },
      { status: 500 }
    );
  }
}

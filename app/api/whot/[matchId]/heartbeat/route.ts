import { NextRequest, NextResponse } from "next/server";
import { createSupabaseAdmin } from "@/utils/supabase/server-admin";
import { checkMatchAccess } from "@/lib/match-access";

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
    if (!token) return NextResponse.json({ success: false, error: "You must log in first" }, { status: 401 });

    const db = createSupabaseAdmin();
    const { data: authData, error: authError } = await db.auth.getUser(token);
    if (authError || !authData.user) return NextResponse.json({ success: false, error: "Invalid or expired session" }, { status: 401 });

    const userId = authData.user.id;
    const access = await checkMatchAccess(db, matchId, userId, "whot");
    if (!access.ok) return NextResponse.json({ success: false, error: access.error }, { status: access.status });

    const { data, error } = await db.rpc("whot_presence", {
      p_match_id: matchId, p_action: "heartbeat", p_user_id: userId,
    });
    if (error) {
      console.error("Whot heartbeat RPC error:", error);
      return NextResponse.json({ success: false, error: "Could not update player presence" }, { status: 500 });
    }
    return NextResponse.json({ ...data, serverNow: Date.now() });
  } catch (error) {
    console.error("Whot heartbeat API error:", error);
    return NextResponse.json({ success: false, error: "Unexpected server error" }, { status: 500 });
  }
}

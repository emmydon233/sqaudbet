import { NextRequest, NextResponse } from "next/server";
import { createSupabaseAdmin } from "@/utils/supabase/server-admin";
import {
  USERNAME_TAKEN_MESSAGE,
  USERNAME_TAKEN_TITLE,
  usernameFormatProblem,
} from "@/lib/username";

/**
 * POST /api/users/username  { username }  - change the signed-in user's username.
 * Validates again on the server; the unique index on lower(btrim(username)) is the final
 * guarantee, so two simultaneous requests for the same name cannot both succeed.
 */
export async function POST(request: NextRequest) {
  try {
    const token = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1];
    if (!token) return NextResponse.json({ success: false, error: "Please sign in." }, { status: 401 });
    const db = createSupabaseAdmin();
    const { data: auth, error: authError } = await db.auth.getUser(token);
    if (authError || !auth.user) return NextResponse.json({ success: false, error: "Your session is invalid." }, { status: 401 });

    const body = await request.json().catch(() => null);
    const username = typeof body?.username === "string" ? body.username.trim() : "";
    const problem = usernameFormatProblem(username);
    if (problem) return NextResponse.json({ success: false, error: problem }, { status: 400 });

    const { data: free, error: checkError } = await db.rpc("is_username_available", {
      p_username: username,
      p_exclude_user: auth.user.id,
    });
    if (checkError) return NextResponse.json({ success: false, error: "Could not check the username." }, { status: 500 });
    if (free !== true) {
      return NextResponse.json({ success: false, title: USERNAME_TAKEN_TITLE, error: USERNAME_TAKEN_MESSAGE }, { status: 409 });
    }

    const { error } = await db.from("profiles").update({ username }).eq("id", auth.user.id);
    if (error) {
      if (error.code === "23505") {
        return NextResponse.json({ success: false, title: USERNAME_TAKEN_TITLE, error: USERNAME_TAKEN_MESSAGE }, { status: 409 });
      }
      console.error("username update failed:", error.message);
      return NextResponse.json({ success: false, error: "Could not update the username." }, { status: 500 });
    }
    return NextResponse.json({ success: true, username });
  } catch (error) {
    console.error("username API error:", error);
    return NextResponse.json({ success: false, error: "Unexpected server error." }, { status: 500 });
  }
}

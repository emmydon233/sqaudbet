import { NextRequest, NextResponse, connection } from "next/server";
import { createSupabaseAdmin } from "@/utils/supabase/server-admin";
import { usernameFormatProblem } from "@/lib/username";

// Best-effort per-instance throttle so the endpoint cannot be used to harvest names quickly.
const hits = new Map<string, { n: number; reset: number }>();
function throttled(ip: string): boolean {
  const now = Date.now();
  const h = hits.get(ip);
  if (!h || h.reset < now) { hits.set(ip, { n: 1, reset: now + 60_000 }); return false; }
  h.n += 1;
  return h.n > 60;
}

/**
 * GET /api/users/check-username?username=Emmy
 * Returns only { available: boolean }. If a valid Bearer token is sent, the caller's own
 * account is excluded so keeping or re-casing their current name counts as available.
 */
export async function GET(request: NextRequest) {
  await connection(); // always evaluated per request, never prerendered
  try {
    const ip = request.headers.get("x-forwarded-for")?.split(",")[0]?.trim() || "unknown";
    if (throttled(ip)) {
      return NextResponse.json({ available: false, error: "Too many checks. Please wait a moment." }, { status: 429 });
    }
    const username = (request.nextUrl.searchParams.get("username") ?? "").trim();
    const problem = usernameFormatProblem(username);
    if (problem) return NextResponse.json({ available: false, error: problem }, { status: 400 });

    const db = createSupabaseAdmin();
    let excludeUserId: string | null = null;
    const token = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1];
    if (token) {
      const { data } = await db.auth.getUser(token);
      excludeUserId = data.user?.id ?? null;
    }
    const { data, error } = await db.rpc("is_username_available", {
      p_username: username,
      p_exclude_user: excludeUserId,
    });
    if (error) {
      console.error("check-username failed:", error.message);
      return NextResponse.json({ available: false, error: "Could not check the username right now." }, { status: 500 });
    }
    return NextResponse.json({ available: data === true });
  } catch (error) {
    console.error("check-username error:", error);
    return NextResponse.json({ available: false, error: "Could not check the username right now." }, { status: 500 });
  }
}

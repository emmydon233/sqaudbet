import { NextRequest, NextResponse, connection } from "next/server";
import { createSupabaseAdmin } from "@/utils/supabase/server-admin";
import { expireDueTurn } from "@/lib/pool/turn";

/**
 * Scheduled server-side sweep (Vercel Cron / any scheduler, every minute or faster).
 * Authorization: Bearer <CRON_SECRET>. It (1) detects stale players and settles disconnect
 * outcomes through the database sweeper, and (2) expires overdue 90 s turns, so matches advance
 * even if nobody's browser is asking. It never touches wallets directly.
 */
export async function GET(request: NextRequest) {
  await connection();
  const secret = process.env.CRON_SECRET;
  const token = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1];
  if (!secret || token !== secret) return NextResponse.json({ success: false, error: "Unauthorized" }, { status: 401 });

  const db = createSupabaseAdmin();
  const { data: settled, error: sweepError } = await db.rpc("pool_sweep_disconnects");
  if (sweepError) console.error("pool_sweep_disconnects failed:", sweepError.message);

  const { data: live } = await db.from("matches").select("id").eq("game", "8-ball Pool").eq("status", "in_progress").limit(200);
  let expired = 0;
  for (const m of live ?? []) {
    const r = await expireDueTurn(db, m.id as string);
    if (r.expired) expired += 1;
  }
  return NextResponse.json({ success: true, disconnectsSettled: settled ?? 0, turnsExpired: expired });
}

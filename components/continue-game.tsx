"use client";

import { useCallback, useEffect, useState } from "react";
import Link from "next/link";
import { supabase } from "@/utils/supabase/client";
import {
  type ContinueMatch,
  continueHref,
  isContinuableGame,
  isUnfinished,
  resultLabel,
  statusLabel,
  UNFINISHED_STATUSES,
} from "@/lib/continue-game";

type Row = ContinueMatch & { opponent: string; result?: string };

/**
 * "Continue Your Game": lists the signed-in user's own unfinished Whot and Pool matches and links
 * back to the SAME match id (/match/<id>). It never creates a match and never touches the wallet,
 * so nobody is charged twice. Finished matches show their final result instead.
 */
export default function ContinueGame() {
  const [rows, setRows] = useState<Row[]>([]);
  const [finished, setFinished] = useState<Row[]>([]);
  const [loaded, setLoaded] = useState(false);

  const load = useCallback(async () => {
    const { data: auth } = await supabase.auth.getUser();
    const me = auth.user?.id;
    if (!me) return;

    const cols = "id,player1_id,player2_id,game,status,stake_amount,created_at";
    const [open, done] = await Promise.all([
      supabase.from("matches").select(cols)
        .or(`player1_id.eq.${me},player2_id.eq.${me}`)
        .in("status", [...UNFINISHED_STATUSES])
        .order("created_at", { ascending: false }).limit(10),
      supabase.from("matches").select(cols)
        .or(`player1_id.eq.${me},player2_id.eq.${me}`)
        .eq("status", "completed")
        .order("created_at", { ascending: false }).limit(3),
    ]);

    const all = [...(open.data ?? []), ...(done.data ?? [])] as ContinueMatch[];
    const relevant = all.filter((m) => isContinuableGame(m.game));
    const opponentIds = [...new Set(relevant.map((m) => (m.player1_id === me ? m.player2_id : m.player1_id)))];
    const names: Record<string, string> = {};
    if (opponentIds.length) {
      const { data: profiles } = await supabase.from("profiles").select("id,username").in("id", opponentIds);
      for (const p of profiles ?? []) names[p.id as string] = p.username as string;
    }

    // Final results come from server-side session rows (read-only; ignored if unavailable).
    const results: Record<string, string> = {};
    const doneIds = relevant.filter((m) => !isUnfinished(m.status)).map((m) => m.id);
    if (doneIds.length) {
      const [pool, whot] = await Promise.all([
        supabase.from("pool_game_sessions").select("match_id,winner_id,end_reason").in("match_id", doneIds),
        supabase.from("whot_game_sessions").select("match_id,winner_id,end_reason").in("match_id", doneIds),
      ]);
      for (const s of [...(pool.data ?? []), ...(whot.data ?? [])] as { match_id: string; winner_id: string | null; end_reason: string | null }[]) {
        const m = relevant.find((x) => x.id === s.match_id);
        if (m) results[s.match_id] = resultLabel(m.status, me, s.winner_id, s.end_reason);
      }
    }

    const toRow = (m: ContinueMatch): Row => ({
      ...m,
      opponent: names[m.player1_id === me ? m.player2_id : m.player1_id] ?? "Player",
      result: results[m.id] ?? "Finished",
    });
    setRows(relevant.filter((m) => isUnfinished(m.status)).map(toRow));
    setFinished(relevant.filter((m) => !isUnfinished(m.status)).map(toRow));
    setLoaded(true);
  }, []);

  useEffect(() => {
    const first = window.setTimeout(() => void load(), 0);
    const t = window.setInterval(() => { if (document.visibilityState === "visible") void load(); }, 15000);
    return () => { window.clearTimeout(first); window.clearInterval(t); };
  }, [load]);

  if (!loaded || (rows.length === 0 && finished.length === 0)) return null;

  return (
    <section id="continue" className="mt-12 scroll-mt-6 rounded-2xl border border-emerald-900 bg-slate-900 p-7">
      <p className="font-semibold uppercase tracking-widest text-emerald-400">Pick up where you left off</p>
      <h2 className="mt-2 text-2xl font-bold">Continue Your Game</h2>

      {rows.length > 0 && (
        <div className="mt-5 grid gap-4 md:grid-cols-2">
          {rows.map((m) => (
            <article key={m.id} className="rounded-xl border border-slate-700 bg-slate-950 p-5">
              <p className="text-sm text-emerald-400">{isContinuableGame(m.game)}</p>
              <h3 className="mt-1 text-xl font-bold">vs @{m.opponent}</h3>
              <p className="mt-2 text-sm text-slate-300">Status: {statusLabel(m.status)}</p>
              <p className="text-sm text-slate-400">Stake: ₦{Number(m.stake_amount).toLocaleString("en-NG")} (already paid, not charged again)</p>
              <Link href={continueHref(m.id)}
                className="mt-4 inline-block rounded-lg bg-emerald-400 px-5 py-2 font-bold text-slate-950">
                Continue {isContinuableGame(m.game)}
              </Link>
            </article>
          ))}
        </div>
      )}

      {finished.length > 0 && (
        <div className="mt-6">
          <p className="text-sm font-semibold text-slate-400">Recently finished</p>
          <ul className="mt-2 space-y-2">
            {finished.map((m) => (
              <li key={m.id} className="rounded-lg bg-slate-950 px-4 py-3 text-sm text-slate-300">
                {isContinuableGame(m.game)} vs @{m.opponent} · ₦{Number(m.stake_amount).toLocaleString("en-NG")} · <span className="font-semibold text-emerald-300">{m.result}</span>
              </li>
            ))}
          </ul>
        </div>
      )}
    </section>
  );
}

"use client";

import { useEffect, useState } from "react";
import { supabase } from "@/utils/supabase/client";

/** Shows the signed-in user's permanent SquadBet UID with Copy / Share. Read-only: users cannot edit it. */
export default function UidCard() {
  const [uid, setUid] = useState<string | null>(null);
  const [state, setState] = useState<"loading" | "ready" | "missing">("loading");
  const [copied, setCopied] = useState(false);

  useEffect(() => {
    let active = true;
    (async () => {
      const { data } = await supabase.auth.getUser();
      if (!data.user) return;
      // Separate query so the page still works if the UID migration has not been applied yet.
      const { data: row, error } = await supabase
        .from("profiles")
        .select("squadbet_uid")
        .eq("id", data.user.id)
        .maybeSingle();
      if (!active) return;
      if (error || !row?.squadbet_uid) setState("missing");
      else { setUid(row.squadbet_uid as string); setState("ready"); }
    })();
    return () => { active = false; };
  }, []);

  async function copy() {
    if (!uid) return;
    try {
      await navigator.clipboard.writeText(uid);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 2000);
    } catch {
      window.prompt("Copy your SquadBet UID:", uid);
    }
  }

  async function share() {
    if (!uid) return;
    const text = `Send me money on SquadBet. My UID is ${uid}`;
    try {
      if (navigator.share) await navigator.share({ title: "My SquadBet UID", text });
      else await copy();
    } catch { /* user cancelled */ }
  }

  if (state === "missing") return null;

  return (
    <div className="rounded-2xl border border-emerald-900 bg-emerald-950/30 p-6">
      <p className="text-xs font-semibold uppercase tracking-widest text-emerald-300">Your SquadBet UID</p>
      <p className="mt-2 font-mono text-2xl font-black tracking-wider" aria-live="polite">
        {state === "loading" ? "..." : uid}
      </p>
      <p className="mt-2 text-xs text-slate-400">Share this to receive money from other SquadBet users.</p>
      <div className="mt-4 flex flex-wrap gap-3">
        <button type="button" onClick={() => void copy()} disabled={!uid}
          className="rounded-lg bg-emerald-400 px-4 py-2 text-sm font-bold text-slate-950 disabled:opacity-50">
          {copied ? "Copied!" : "Copy UID"}
        </button>
        <button type="button" onClick={() => void share()} disabled={!uid}
          className="rounded-lg border border-emerald-700 px-4 py-2 text-sm font-bold text-emerald-200 disabled:opacity-50">
          Share
        </button>
      </div>
    </div>
  );
}

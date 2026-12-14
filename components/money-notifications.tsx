"use client";

import { useEffect, useState } from "react";
import { supabase } from "@/utils/supabase/client";

type Note = { id: string; title: string; body: string; created_at: string };

/**
 * Shows unread in-app notifications (e.g. "Money Received!") and listens for new ones in real time.
 * Rows are created only by the database transfer function after the debit and credit both succeed.
 */
export default function MoneyNotifications() {
  const [notes, setNotes] = useState<Note[]>([]);

  useEffect(() => {
    let active = true;
    let cleanup: (() => void) | undefined;

    (async () => {
      const { data } = await supabase.auth.getUser();
      const userId = data.user?.id;
      if (!userId || !active) return;

      const { data: unread, error } = await supabase
        .from("notifications")
        .select("id,title,body,created_at")
        .eq("user_id", userId)
        .is("read_at", null)
        .order("created_at", { ascending: false })
        .limit(5);
      if (active && !error && unread) setNotes(unread as Note[]);

      const channel = supabase
        .channel(`notifications-${userId}`)
        .on("postgres_changes",
          { event: "INSERT", schema: "public", table: "notifications", filter: `user_id=eq.${userId}` },
          (payload) => {
            const n = payload.new as Note;
            setNotes((prev) => (prev.some((p) => p.id === n.id) ? prev : [n, ...prev].slice(0, 5)));
            try {
              if (typeof Notification !== "undefined" && Notification.permission === "granted") {
                new Notification(n.title, { body: n.body });
              }
            } catch { /* optional enhancement only */ }
          })
        .subscribe();
      cleanup = () => { void supabase.removeChannel(channel); };
    })();

    return () => { active = false; cleanup?.(); };
  }, []);

  async function dismiss(id: string) {
    setNotes((prev) => prev.filter((n) => n.id !== id));
    await supabase.from("notifications").update({ read_at: new Date().toISOString() }).eq("id", id);
  }

  if (notes.length === 0) return null;
  return (
    <div className="fixed right-4 top-4 z-50 w-[min(92vw,22rem)] space-y-3" role="status" aria-live="polite">
      {notes.map((n) => (
        <div key={n.id} className="rounded-xl border border-emerald-500/40 bg-slate-900 p-4 shadow-xl">
          <p className="font-bold text-emerald-300">{n.title}</p>
          <p className="mt-1 text-sm text-slate-200">{n.body}</p>
          <button type="button" onClick={() => void dismiss(n.id)} className="mt-3 text-xs font-semibold text-slate-400 underline">
            Dismiss
          </button>
        </div>
      ))}
    </div>
  );
}

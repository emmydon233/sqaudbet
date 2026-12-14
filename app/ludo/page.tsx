import Link from "next/link";

// Ludo gameplay is not ready. This page intentionally contains no game logic,
// no match creation and no stake handling. The previous implementation is kept
// in the project backup and can be restored when Ludo launches.
export default function LudoComingSoonPage() {
  return (
    <main className="flex min-h-screen items-center justify-center bg-slate-950 px-4 text-white">
      <div className="w-full max-w-md rounded-2xl border border-slate-800 bg-slate-900 p-8 text-center">
        <div className="mx-auto flex h-16 w-16 items-center justify-center rounded-xl bg-emerald-400 text-3xl font-black text-slate-950">
          L
        </div>
        <h1 className="mt-5 text-3xl font-black">Ludo</h1>
        <p className="mt-2 text-lg font-semibold text-emerald-300">Coming Soon</p>
        <p className="mt-3 text-sm text-slate-400">
          Ludo is not ready yet and cannot be played or staked on. Try 8-ball Pool or Whot in the meantime.
        </p>
        <Link
          href="/dashboard"
          className="mt-6 inline-block rounded-xl bg-emerald-400 px-5 py-3 font-bold text-slate-950"
        >
          ← Back to dashboard
        </Link>
      </div>
    </main>
  );
}

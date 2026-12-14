"use client";

import { FormEvent, useState } from "react";
import {
  formatKoboAsNaira,
  insufficientBalanceMessage,
  transferFeeKobo,
  transferTotalKobo,
  validateTransferAmountNaira,
} from "@/lib/transfer-limits";

type Recipient = { username: string; uid: string };

function createTransferAttemptKey(): string {
  try {
    if (typeof globalThis.crypto?.randomUUID === "function") {
      return globalThis.crypto.randomUUID();
    }

    if (typeof globalThis.crypto?.getRandomValues === "function") {
      const bytes = new Uint8Array(16);
      globalThis.crypto.getRandomValues(bytes);
      return Array.from(bytes, (byte) =>
        byte.toString(16).padStart(2, "0")
      ).join("");
    }
  } catch {
    // Use the fallback below if browser crypto is unavailable.
  }

  return `transfer-${Date.now()}-${Math.random().toString(36).slice(2)}-${Math.random().toString(36).slice(2)}`;
}

const naira = (n: number) => `₦${n.toLocaleString("en-NG")}`;
const inputClass =
  "w-full rounded-xl border border-slate-700 bg-slate-950 px-4 py-3 text-white outline-none focus:border-emerald-400";

/** Send Money by SquadBet UID. All money movement happens on the server; this only collects input. */
export default function SendMoney({ token, availableKobo, onDone }: { token: string; availableKobo: number; onDone: () => void }) {
  const [uid, setUid] = useState("");
  const [recipient, setRecipient] = useState<Recipient | null>(null);
  const [amount, setAmount] = useState("");
  const [password, setPassword] = useState("");
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [success, setSuccess] = useState("");
  // One key per transfer attempt, so an accidental double submit or retry cannot send twice.
  const [attemptKey, setAttemptKey] = useState(() => createTransferAttemptKey());

  // Limits, fee and messages come from lib/transfer-limits.ts (integer kobo, no floating point).
  const amountNaira = Number(amount);
  const amountCheck = validateTransferAmountNaira(amount);
  const amountValid = amountCheck.ok;
  const amountKobo = amountCheck.ok ? amountCheck.amountKobo : 0;
  // Mandatory 5% fee is paid by the sender on top of the amount; the recipient receives the full amount.
  const feeKobo = transferFeeKobo(amountKobo);
  const totalKobo = transferTotalKobo(amountKobo);
  const enough = amountValid && totalKobo <= availableKobo;

  async function call(payload: Record<string, unknown>) {
    const res = await fetch("/api/wallet/transfer", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      body: JSON.stringify(payload),
    });
    return { ok: res.ok, data: await res.json().catch(() => ({})) };
  }

  async function lookup(e: FormEvent) {
    e.preventDefault();
    setError(""); setSuccess(""); setBusy(true);
    try {
      const r = await call({ action: "lookup", uid });
      if (!r.ok || !r.data.success) { setRecipient(null); setError(r.data.error ?? "Could not look up that UID."); return; }
      setRecipient(r.data.recipient as Recipient);
    } catch { setError("Network problem. Please try again."); }
    finally { setBusy(false); }
  }

  async function send(e: FormEvent) {
    e.preventDefault();
    if (!recipient || !enough || busy) return;
    setError(""); setBusy(true);
    try {
      const r = await call({ action: "send", uid: recipient.uid, amountNaira, password, idempotencyKey: attemptKey });
      if (!r.ok || !r.data.success) { setError(r.data.error ?? "The transfer failed. No money was moved."); return; }
      setSuccess(`Transfer successful: @${recipient.username} received ${formatKoboAsNaira(amountKobo)}. Fee ${formatKoboAsNaira(feeKobo)}. Total debited ${formatKoboAsNaira(totalKobo)}. Reference ${r.data.reference}.`);
      setRecipient(null); setUid(""); setAmount(""); setPassword(""); setConfirming(false);
      setAttemptKey(createTransferAttemptKey());
      onDone();
    } catch { setError("Network problem. Check your wallet history before trying again."); }
    finally { setBusy(false); }
  }

  return (
    <div className="mx-auto max-w-xl">
      <h2 className="text-xl font-bold">Send money to a SquadBet user</h2>
      <p className="mt-2 text-sm text-slate-400">Enter their SquadBet UID. Transfers are instant. Minimum ₦500, maximum ₦50,000. A 5% transfer fee is added for the sender; the recipient receives the full amount.</p>

      {success && <p role="status" className="mt-4 rounded-xl border border-emerald-500/30 bg-emerald-500/10 p-4 text-sm text-emerald-200">{success}</p>}
      {error && <p role="alert" className="mt-4 rounded-xl border border-red-500/30 bg-red-500/10 p-4 text-sm text-red-200">{error}</p>}

      {!recipient ? (
        <form onSubmit={lookup} className="mt-5 space-y-4">
          <label className="block text-sm text-slate-300" htmlFor="recipient-uid">Recipient SquadBet UID</label>
          <input id="recipient-uid" className={`${inputClass} font-mono uppercase`} placeholder="SB-XXXX-XXXX"
            value={uid} onChange={(e) => setUid(e.target.value)} maxLength={12} autoComplete="off" required />
          <button type="submit" disabled={busy || uid.trim().length < 12}
            className="w-full rounded-xl bg-emerald-400 px-4 py-3 font-bold text-slate-950 disabled:opacity-50">
            {busy ? "Looking up..." : "Find recipient"}
          </button>
        </form>
      ) : (
        <form onSubmit={send} className="mt-5 space-y-4">
          <div className="flex items-center gap-3 rounded-xl bg-slate-950 p-4">
            <div className="flex h-12 w-12 items-center justify-center rounded-full bg-emerald-400 text-lg font-black text-slate-950" aria-hidden="true">
              {recipient.username.slice(0, 1).toUpperCase()}
            </div>
            <div>
              <p className="font-bold">@{recipient.username}</p>
              <p className="font-mono text-xs text-slate-400">{recipient.uid}</p>
            </div>
            <button type="button" onClick={() => { setRecipient(null); setConfirming(false); setError(""); }}
              className="ml-auto text-xs text-emerald-300 underline">Change</button>
          </div>

          <label className="block text-sm text-slate-300" htmlFor="send-amount">Amount (₦)</label>
          <input id="send-amount" className={inputClass} inputMode="numeric" value={amount}
            onChange={(e) => { setAmount(e.target.value.replace(/\D/g, "")); setConfirming(false); }} placeholder="e.g. 5000" required />
          <p className="text-xs text-slate-500">Available balance: {naira(Math.floor(availableKobo / 100))}</p>
          {amount !== "" && !amountCheck.ok && <p role="alert" className="text-sm text-red-300">{amountCheck.error}</p>}
          {amountValid && !enough && <p role="alert" className="text-sm text-red-300">{insufficientBalanceMessage(amountKobo)}</p>}

          {amountValid && enough && (
            <div className="rounded-xl border border-slate-700 bg-slate-950 p-4 text-sm">
              <p className="font-bold">Transfer summary</p>
              <p className="mt-2 text-slate-300">To: @{recipient.username} ({recipient.uid})</p>
              <p className="text-slate-300">Recipient receives: {formatKoboAsNaira(amountKobo)}</p>
              <p className="text-slate-300">Transfer fee (5%, paid by you): {formatKoboAsNaira(feeKobo)}</p>
              <p className="font-semibold text-emerald-300">Total debited from you: {formatKoboAsNaira(totalKobo)}</p>
            </div>
          )}

          {!confirming ? (
            <button type="button" disabled={!enough} onClick={() => setConfirming(true)}
              className="w-full rounded-xl bg-emerald-400 px-4 py-3 font-bold text-slate-950 disabled:opacity-50">
              Review transfer
            </button>
          ) : (
            <>
              <label className="block text-sm text-slate-300" htmlFor="send-password">Confirm with your account password</label>
              <input id="send-password" type="password" className={inputClass} value={password}
                onChange={(e) => setPassword(e.target.value)} autoComplete="current-password" required />
              <button type="submit" disabled={busy || !password || !enough}
                className="w-full rounded-xl bg-emerald-400 px-4 py-3 font-bold text-slate-950 disabled:opacity-50">
                {busy ? "Sending..." : `Confirm and pay ${formatKoboAsNaira(totalKobo)}`}
              </button>
            </>
          )}
        </form>
      )}
    </div>
  );
}

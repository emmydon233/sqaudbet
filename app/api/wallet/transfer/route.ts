import { NextRequest, NextResponse } from "next/server";
import { createClient } from "@supabase/supabase-js";
import { createSupabaseAdmin } from "@/utils/supabase/server-admin";
import {
  MAX_TRANSFER_MESSAGE,
  MIN_TRANSFER_MESSAGE,
  insufficientBalanceMessage,
  transferTotalKobo,
  validateTransferAmountNaira,
} from "@/lib/transfer-limits";

const UID_PATTERN = /^SB-[A-Z0-9]{4}-[A-Z0-9]{4}$/;

const ERRORS: Record<string, { status: number; message: string }> = {
  SB405: { status: 400, message: MIN_TRANSFER_MESSAGE },
  SB406: { status: 400, message: MAX_TRANSFER_MESSAGE },
  SB404: { status: 404, message: "No SquadBet user was found with that UID." },
  SB400: { status: 400, message: "You cannot send money to yourself." },
  "22023": { status: 400, message: "Invalid transfer details." },
};

/**
 * POST /api/wallet/transfer
 *   { action: "lookup", uid }
 *   { action: "send", uid, amountNaira, password, idempotencyKey }
 * The browser never touches wallet balances. The session token identifies the sender, the account
 * password is re-confirmed (no transaction PIN exists yet), and the database function moves the money
 * (sender pays amount + mandatory 5% fee, recipient receives the full amount), writes the ledger rows and creates the recipient notification in ONE transaction.
 */
export async function POST(request: NextRequest) {
  try {
    const token = request.headers.get("authorization")?.match(/^Bearer\s+(.+)$/i)?.[1];
    if (!token) return NextResponse.json({ success: false, error: "Please sign in." }, { status: 401 });
    const db = createSupabaseAdmin();
    const { data: auth, error: authError } = await db.auth.getUser(token);
    if (authError || !auth.user) return NextResponse.json({ success: false, error: "Your session is invalid. Please sign in again." }, { status: 401 });

    const body = await request.json().catch(() => null);
    const uid = typeof body?.uid === "string" ? body.uid.trim().toUpperCase() : "";
    if (!UID_PATTERN.test(uid)) {
      return NextResponse.json({ success: false, error: "Enter a valid SquadBet UID, for example SB-XXXX-XXXX." }, { status: 400 });
    }

    if (body?.action === "lookup") {
      const { data, error } = await db.rpc("lookup_transfer_recipient", { p_sender: auth.user.id, p_uid: uid });
      if (error) return NextResponse.json({ success: false, error: "Could not look up that UID." }, { status: 500 });
      const row = Array.isArray(data) ? data[0] : null;
      if (!row) return NextResponse.json({ success: false, error: "No other SquadBet user was found with that UID." }, { status: 404 });
      return NextResponse.json({ success: true, recipient: { username: row.username, uid: row.squadbet_uid } });
    }

    if (body?.action !== "send") {
      return NextResponse.json({ success: false, error: "Unsupported action." }, { status: 400 });
    }

    // Limits are enforced here AND again inside send_money_by_uid, so neither the UI nor this route is the only guard.
    const amountCheck = validateTransferAmountNaira(body.amountNaira);
    if (!amountCheck.ok) {
      return NextResponse.json({ success: false, error: amountCheck.error }, { status: 400 });
    }
    const amountKobo = amountCheck.amountKobo;
    const idempotencyKey = typeof body.idempotencyKey === "string" ? body.idempotencyKey : "";
    if (idempotencyKey.length < 8 || idempotencyKey.length > 100) {
      return NextResponse.json({ success: false, error: "Missing request key. Please try again." }, { status: 400 });
    }
    const password = typeof body.password === "string" ? body.password : "";
    if (!password || !auth.user.email) {
      return NextResponse.json({ success: false, error: "Enter your account password to confirm the transfer." }, { status: 400 });
    }

    // Server-side balance check (amount + 5% fee) before the password round trip. The database repeats this
    // check atomically under a row lock, which is the one that actually protects the balance.
    const { data: wallet } = await db.from("wallets").select("available_balance_kobo").eq("user_id", auth.user.id).maybeSingle();
    if (Number(wallet?.available_balance_kobo ?? 0) < transferTotalKobo(amountKobo)) {
      return NextResponse.json({ success: false, error: insufficientBalanceMessage(amountKobo) }, { status: 400 });
    }

    // Re-confirm the password with a throwaway client (nothing is stored or returned).
    const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
    const publishable = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
    if (!url || !publishable) return NextResponse.json({ success: false, error: "Server is not configured." }, { status: 500 });
    const verifier = createClient(url, publishable, { auth: { persistSession: false, autoRefreshToken: false } });
    const { error: pwError } = await verifier.auth.signInWithPassword({ email: auth.user.email, password });
    if (pwError) return NextResponse.json({ success: false, error: "Incorrect password. The transfer was not sent." }, { status: 403 });

    const { data, error } = await db.rpc("send_money_by_uid", {
      p_sender: auth.user.id,
      p_recipient_uid: uid,
      p_amount_kobo: amountKobo,
      p_idempotency_key: idempotencyKey,
    });
    if (error) {
      // SB402 = the in-transaction balance check failed (e.g. a concurrent spend); same exact message.
      if (error.code === "SB402") {
        return NextResponse.json({ success: false, error: insufficientBalanceMessage(amountKobo) }, { status: 400 });
      }
      const mapped = ERRORS[error.code ?? ""];
      if (mapped) return NextResponse.json({ success: false, error: mapped.message }, { status: mapped.status });
      console.error("Transfer failed:", error.message);
      return NextResponse.json({ success: false, error: "The transfer could not be completed. No money was moved." }, { status: 500 });
    }
    return NextResponse.json({
      success: true,
      duplicate: Boolean(data?.duplicate),
      reference: data?.reference,
      amountKobo: data?.amountKobo,
      feeKobo: data?.feeKobo ?? null,
      totalDebitedKobo: data?.totalDebitedKobo ?? null,
      recipientUsername: data?.recipientUsername ?? null,
    });
  } catch (error) {
    console.error("Transfer API error:", error);
    return NextResponse.json({ success: false, error: "Unexpected server error. No money was moved." }, { status: 500 });
  }
}

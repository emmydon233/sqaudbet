/**
 * Send Money limits and fee maths. Everything is integer KOBO (1 naira = 100 kobo) so no floating point
 * is ever involved in money. The database function `send_money_by_uid` enforces the same numbers;
 * keep the two in step (tests assert it).
 */
export const TRANSFER_MIN_NAIRA = 500;
export const TRANSFER_MAX_NAIRA = 50000;
export const TRANSFER_MIN_KOBO = TRANSFER_MIN_NAIRA * 100;
export const TRANSFER_MAX_KOBO = TRANSFER_MAX_NAIRA * 100;
export const TRANSFER_INCREMENT_NAIRA = 500;
export const TRANSFER_INCREMENT_KOBO = TRANSFER_INCREMENT_NAIRA * 100;
export const TRANSFER_INCREMENT_MESSAGE =
  "Transfer amounts must be in increments of ₦500 (₦500, ₦1,000, ₦1,500, etc.).";
/** Mandatory fee, charged to the sender on top of the amount. The recipient receives the full amount. */
export const TRANSFER_FEE_PERCENT = 5;

export const MIN_TRANSFER_MESSAGE = "Minimum transfer amount is ₦500.";
export const MAX_TRANSFER_MESSAGE = "Maximum transfer amount is ₦50,000.";

/** 5% of the amount, in whole kobo. Amounts are whole naira, so this is always exact. */
export function transferFeeKobo(amountKobo: number): number {
  return Math.floor((amountKobo * TRANSFER_FEE_PERCENT) / 100);
}

/** What the sender is debited: amount + fee. */
export function transferTotalKobo(amountKobo: number): number {
  return amountKobo + transferFeeKobo(amountKobo);
}

/** "₦5,250" for whole naira, "₦526.05" when kobo are involved. */
export function formatKoboAsNaira(kobo: number): string {
  const whole = Math.floor(kobo / 100);
  const rem = kobo % 100;
  const base = whole.toLocaleString("en-NG");
  return rem === 0 ? `₦${base}` : `₦${base}.${String(rem).padStart(2, "0")}`;
}

export function insufficientBalanceMessage(amountKobo: number): string {
  return `Insufficient balance. You need ${formatKoboAsNaira(transferTotalKobo(amountKobo))} to complete this transfer, including the 5% fee.`;
}

export type AmountCheck = { ok: true; amountKobo: number } | { ok: false; error: string };

/** Validates a whole-naira amount against the limits. Returns the exact user-facing message on failure. */
export function validateTransferAmountNaira(value: unknown): AmountCheck {
  const naira = typeof value === "number" ? value : typeof value === "string" && value.trim() !== "" ? Number(value) : NaN;
  if (!Number.isFinite(naira) || !Number.isInteger(naira) || naira <= 0) {
    return { ok: false, error: "Enter a whole-naira amount." };
  }
  if (naira < TRANSFER_MIN_NAIRA) return { ok: false, error: MIN_TRANSFER_MESSAGE };
  if (naira > TRANSFER_MAX_NAIRA) return { ok: false, error: MAX_TRANSFER_MESSAGE };
  if (naira % TRANSFER_INCREMENT_NAIRA !== 0) {
    return { ok: false, error: TRANSFER_INCREMENT_MESSAGE };
  }
  return { ok: true, amountKobo: naira * 100 };
}

-- SquadBet: Store the full name of the bank account holder
-- supplied with manual OPay deposit requests.
-- Nullable to preserve all historical payment records.

ALTER TABLE public.payment_transactions
ADD COLUMN IF NOT EXISTS sender_account_name text;

COMMENT ON COLUMN public.payment_transactions.sender_account_name IS
'Full name supplied by the user for the bank account used to send a manual OPay deposit. Informational only; not proof of payment.';
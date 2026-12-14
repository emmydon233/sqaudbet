# SquadBet changes (December 2026 pass) - review package

NOTHING has been run against Supabase, deployed or pushed. SQL: see `supabase/migration-package/README.md`
(ordered table, impact, rollback) and `supabase/migration-package/ALL_IN_ORDER.sql`.
Read-only diagnostics for what the repo cannot show: `supabase/diagnostics/inspect_live_schema_READ_ONLY.sql`.

## Implemented (code) and tested
- Challenge acceptance: exact insufficient-funds message, nothing created/deducted; stake + balance shown.
- Transfers: sender pays amount + mandatory 5% fee, recipient gets the full amount, fee -> platform_earnings, notification only after success.
- Pool: 90 s timer; late shots rejected; turns expire server-side (heartbeat + `/api/pool/sweep`); 5-minute single-player reconnect/forfeit; immediate atomic idempotent refund when both disconnect.
- Whot: empty draw pile is routed to the existing server-side exhaustion resolution before draw/market can run (never a new pile).
- UID + case-insensitive unique usernames (DB + API + live feedback), Continue Your Game, match-access gate on all Whot/Pool APIs, Ludo disabled, virtual coins removed, emails hidden, mojibake fixed.

## Blocked / not implemented (genuinely)
1. Whot `whot_market_draw` live definition is not in the repo. The API guard stops the empty-pile path from reaching it, but
   the function itself is not fixed or replaced; Pick Two Option A and tie/refund rely on repo patch 202611220002 being applied live (diagnostic 2).
2. Pool match final status stays `cancelled` (live CHECK on matches.status unknown); reason stored as end_reason `both_disconnected_refund`.
3. Transaction PIN does not exist; transfers re-confirm the account password instead.
4. Transfer ledger entries use entry_type `adjustment` (existing CHECK has no transfer type; not altered).
5. Realtime Presence not changed; detection = heartbeat + last-seen + sweeper (now immediate refund).
6. A scheduler must call `/api/pool/sweep` (needs `CRON_SECRET`) for matches where nobody is connected; connected players trigger expiry via heartbeat.
7. All DB tests ran on a throwaway Postgres with stand-in tables, not your real schema.


## Update 2026-12-11: Send Money limits corrected to N500 - N50,000
- Limits: min N500, max N50,000 (was N100 - N500,000 in UI, API and SQL). 5% fee on top, recipient receives the full amount (unchanged).
- Shared helper `lib/transfer-limits.ts` (integer kobo). UI (`components/send-money.tsx`) and API (`app/api/wallet/transfer/route.ts`) use it; the API also checks the available balance (amount + 5%) before calling the database.
- Database: `send_money_by_uid` enforces limits (SQLSTATE SB405 / SB406) and the balance check under the wallet row lock (SB402, exact message). Part 4 corrected; separate review migration `202612110001_transfer_limits_500_to_50000.sql` (function only). NOT applied anywhere.

\set ON_ERROR_STOP 0
\pset tuples_only on
\pset format unaligned
-- P1=...a  P2=...b ; stake N1,000 => net 95000 kobo each, reserved already held.
insert into wallets(user_id,available_balance_kobo,reserved_balance_kobo) values
 ('00000000-0000-0000-0000-00000000000a',100,95000),('00000000-0000-0000-0000-00000000000b',200,95000),
 ('00000000-0000-0000-0000-00000000000c',100,95000),('00000000-0000-0000-0000-00000000000d',200,95000),
 ('00000000-0000-0000-0000-00000000000e',100,95000),('00000000-0000-0000-0000-00000000000f',200,95000);
insert into matches(id,player1_id,player2_id,game,stake_amount,status) values
 ('30000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-00000000000a','00000000-0000-0000-0000-00000000000b','8-ball Pool',1000,'in_progress'),
 ('30000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-00000000000c','00000000-0000-0000-0000-00000000000d','8-ball Pool',1000,'in_progress'),
 ('30000000-0000-0000-0000-000000000003','00000000-0000-0000-0000-00000000000e','00000000-0000-0000-0000-00000000000f','8-ball Pool',1000,'in_progress');
insert into pool_game_sessions(match_id,game_state,started_at) values
 ('30000000-0000-0000-0000-000000000001','{"stake_net_kobo":95000}',now()),
 ('30000000-0000-0000-0000-000000000002','{"stake_net_kobo":95000}',now()),
 ('30000000-0000-0000-0000-000000000003','{"stake_net_kobo":95000}',now()-interval '2 minutes');

-- Scenario 1: ONE player leaves -> no refund, 5-minute window starts.
set test.uid='00000000-0000-0000-0000-00000000000a';
select 'S1 leave p1: ' || pool_presence('30000000-0000-0000-0000-000000000001','leave','00000000-0000-0000-0000-00000000000a')::text;
select 'S1 resolve (deadline in future): ' || pool_resolve_disconnect('30000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-00000000000a')::text;
select 'S1 ledger rows: ' || count(*) from wallet_ledger;
-- Scenario 1b: p1 reconnects within window -> resumes, deadline cleared.
select 'S1b heartbeat p1: ' || pool_presence('30000000-0000-0000-0000-000000000001','heartbeat','00000000-0000-0000-0000-00000000000a')::text;
select 'S1b deadline null: ' || (disconnect_deadline is null) from pool_game_sessions where match_id='30000000-0000-0000-0000-000000000001';

-- Scenario 2: BOTH leave -> immediate refund (well before 5 minutes).
select 'S2 leave p1: ' || pool_presence('30000000-0000-0000-0000-000000000001','leave','00000000-0000-0000-0000-00000000000a')::text;
set test.uid='00000000-0000-0000-0000-00000000000b';
select 'S2 leave p2: ' || pool_presence('30000000-0000-0000-0000-000000000001','leave','00000000-0000-0000-0000-00000000000b')::text;
select 'S2 wallets: ' || user_id || ' avail=' || available_balance_kobo || ' reserved=' || reserved_balance_kobo from wallets where user_id in ('00000000-0000-0000-0000-00000000000a','00000000-0000-0000-0000-00000000000b') order by user_id;
select 'S2 ledger refunds: ' || count(*) || ' sum=' || coalesce(sum(amount_kobo),0) from wallet_ledger where entry_type='refund';
select 'S2 tx refunds: ' || count(*) from wallet_transactions where transaction_type='refund';
select 'S2 session: ' || settlement_status || ' / ' || end_reason || ' / winner=' || coalesce(winner_id::text,'none') from pool_game_sessions where match_id='30000000-0000-0000-0000-000000000001';
select 'S2 match status: ' || status from matches where id='30000000-0000-0000-0000-000000000001';

-- Scenario 3: repeated calls must not refund again, and no forfeit can follow.
select 'S3 repeat resolve: ' || pool_resolve_disconnect('30000000-0000-0000-0000-000000000001','00000000-0000-0000-0000-00000000000b')::text;
select 'S3 repeat refund fn: ' || pool_refund_both_disconnected('30000000-0000-0000-0000-000000000001')::text;
select 'S3 repeat leave: ' || pool_presence('30000000-0000-0000-0000-000000000001','leave','00000000-0000-0000-0000-00000000000b')::text;
select 'S3 totals: ledger=' || (select count(*) from wallet_ledger) || ' tx=' || (select count(*) from wallet_transactions) || ' p1avail=' || (select available_balance_kobo from wallets where user_id='00000000-0000-0000-0000-00000000000a');
select 'S3 win payouts: ' || count(*) from wallet_ledger where entry_type='payout';

-- Scenario 4: one player gone, deadline passes -> connected player wins, once.
update pool_game_sessions set player1_disconnected_at=now()-interval '6 minutes', disconnect_deadline=now()-interval '1 minute' where match_id='30000000-0000-0000-0000-000000000002';
set test.uid='00000000-0000-0000-0000-00000000000d';
select 'S4 forfeit: ' || pool_resolve_disconnect('30000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-00000000000d')::text;
select 'S4 repeat: ' || pool_resolve_disconnect('30000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-00000000000d')::text;
select 'S4 winner wallet avail=' || available_balance_kobo || ' reserved=' || reserved_balance_kobo from wallets where user_id='00000000-0000-0000-0000-00000000000d';
select 'S4 payout rows: ' || count(*) from wallet_ledger where entry_type='payout';
select 'S4 refund after forfeit: ' || pool_refund_both_disconnected('30000000-0000-0000-0000-000000000002')::text;

-- Scenario 5: BOTH players silently absent (no disconnect flags yet).
-- The absence timestamps are inferred from their last heartbeats; refund immediately.
update pool_game_sessions
set player1_last_seen=now()-interval '90 seconds',
    player2_last_seen=now()-interval '80 seconds'
where match_id='30000000-0000-0000-0000-000000000003';
select 'S5 silent mutual refund: ' || pool_refund_if_both_absent('30000000-0000-0000-0000-000000000003')::text;
select 'S5 ledger refunds: ' || count(*) from wallet_ledger where entry_type='refund';
select 'S5 session: ' || settlement_status || ' / ' || end_reason
from pool_game_sessions where match_id='30000000-0000-0000-0000-000000000003';

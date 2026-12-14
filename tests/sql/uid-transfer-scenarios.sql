\set ON_ERROR_STOP 0
\pset tuples_only on
\pset format unaligned
\set A '00000000-0000-0000-0000-00000000000a'
\set B '00000000-0000-0000-0000-00000000000b'
\set C '00000000-0000-0000-0000-00000000000c'
-- UID / username
insert into auth.users values ('00000000-0000-0000-0000-0000000000f1');
select 'U1 dup username EMMY: ' where false;
insert into profiles(id,username) values ('00000000-0000-0000-0000-0000000000f1','EMMY');
insert into profiles(id,username) values ('00000000-0000-0000-0000-0000000000f1','emmy ');
insert into profiles(id,username) values ('00000000-0000-0000-0000-0000000000f1','bad name!');
insert into profiles(id,username) values ('00000000-0000-0000-0000-0000000000f1','NewPlayer');
select 'U2 new user got uid: ' || squadbet_uid from profiles where username='NewPlayer';
update profiles set username='TUNDE_9' where id=:'C';
select 'U3 rename ada->TUNDE_9 (taken, must fail above): ' || username from profiles where id=:'C';
update profiles set username='EMMY' where id=:'A';
select 'U4 own case-change Emmy->EMMY allowed: ' || username from profiles where id=:'A';
update profiles set username='Ada2' where id=:'C';
select 'U5 free rename ok: ' || username from profiles where id=:'C';
update profiles set squadbet_uid='SB-AAAA-BBBB' where id=:'C';
update profiles set squadbet_uid=NULL where id=:'C';
select 'U6 uid unchanged: ' || (select squadbet_uid from profiles where id=:'C') ;
select 'U7 available(Ada2 for others): ' || is_username_available('ada2') || ' / free name: ' || is_username_available('zzz_free') || ' / own excluded: ' || is_username_available('ada2', :'C');
select 'U8 1000 uids distinct: ' || count(distinct generate_squadbet_uid()) from generate_series(1,1000);
-- Transfers
insert into wallets(user_id,available_balance_kobo) values (:'A',1000000),(:'B',0) on conflict (user_id) do update set available_balance_kobo=excluded.available_balance_kobo;
select squadbet_uid as uidb from profiles where id=:'B' \gset
select squadbet_uid as uida from profiles where id=:'A' \gset
select 'T1 success: ' || send_money_by_uid(:'A', :'uidb', 500000, 'idem-key-0001')::text;
select 'T1 wallets A/B (sender pays 5% fee): ' || (select available_balance_kobo from wallets where user_id=:'A') || '/' || (select available_balance_kobo from wallets where user_id=:'B');
select 'T1 ledger rows: ' || count(*) from wallet_ledger where reference like 'transfer-%';
select 'T1 fee: ' || (select fee_kobo from wallet_transfers limit 1) || ' platform_earnings=' || (select coalesce(sum(amount_kobo),0) from platform_earnings where source_reference like 'transfer-fee:%');
select 'T1 notification: ' || title || ' | ' || body from notifications;
select 'T2 duplicate key: ' || send_money_by_uid(:'A', :'uidb', 500000, 'idem-key-0001')::text;
select 'T2 balances unchanged A/B: ' || (select available_balance_kobo from wallets where user_id=:'A') || '/' || (select available_balance_kobo from wallets where user_id=:'B') || ' notifs=' || (select count(*) from notifications) || ' transfers=' || (select count(*) from wallet_transfers);
select 'T3 insufficient: ' || send_money_by_uid(:'B', :'uida', 900000, 'idem-key-0002')::text;
-- B has 500000: 480000 + 5% (24000) = 504000 > 500000 must be rejected even though 480000 alone would fit
select 'T3c amount fits but amount+fee does not: ' || send_money_by_uid(:'B', :'uida', 480000, 'idem-key-0009')::text;
select 'T3b insufficient (small): ' || send_money_by_uid(:'B', :'uida', 500001, 'idem-key-0003')::text;
select 'T4 self: ' || send_money_by_uid(:'A', :'uida', 50000, 'idem-key-0004')::text;
select 'T5 bad uid: ' || send_money_by_uid(:'A', 'SB-NOPE-0000', 50000, 'idem-key-0005')::text;
select 'T6 bad amounts: ' || send_money_by_uid(:'A', :'uidb', 0, 'idem-key-0006')::text;
select 'T6b: ' || send_money_by_uid(:'A', :'uidb', 5000, 'idem-key-0007')::text;
select 'T6c fractional naira: ' || send_money_by_uid(:'A', :'uidb', 10050, 'idem-key-0008')::text;
select 'T7 after failures: notifs=' || (select count(*) from notifications) || ' transfers=' || (select count(*) from wallet_transfers) || ' ledger=' || (select count(*) from wallet_ledger where reference like 'transfer-%') || ' A=' || (select available_balance_kobo from wallets where user_id=:'A') || ' B=' || (select available_balance_kobo from wallets where user_id=:'B');
select 'T8 lookup: ' || coalesce((select username from lookup_transfer_recipient(:'A', :'uidb')),'none') || ' self-lookup: ' || coalesce((select username from lookup_transfer_recipient(:'A', :'uida')),'none');

-- ================= Transfer LIMITS N500-N50,000, 5% fee on top (all amounts in kobo) =================
-- C is the sender, A the recipient. C starts with N200,000.
insert into wallets(user_id,available_balance_kobo) values (:'C',20000000) on conflict (user_id) do update set available_balance_kobo=excluded.available_balance_kobo;
select available_balance_kobo as a0 from wallets where user_id = :'A' \gset
select count(*) as n0 from notifications \gset
select count(*) as t0 from wallet_transfers \gset
select 'L1 begin below-min 49900 (N499)';
select 'L1 result: ' || send_money_by_uid(:'C', :'uida', 49900, 'lim-key-0001')::text;
select 'L1 after: C=' || (select available_balance_kobo from wallets where user_id=:'C') || ' transfers+' || ((select count(*) from wallet_transfers) - :t0) || ' notifs+' || ((select count(*) from notifications) - :n0);
select 'L2 min 50000 (N500): ' || send_money_by_uid(:'C', :'uida', 50000, 'lim-key-0002')::text;
select 'L2 fee/total: ' || (select fee_kobo from wallet_transfers where idempotency_key='lim-key-0002') || '/' || (20000000 - (select available_balance_kobo from wallets where user_id=:'C'));
select 'L3 5000 (N5,000): ' || send_money_by_uid(:'C', :'uida', 500000, 'lim-key-0003')::text;
select 'L3 fee: ' || (select fee_kobo from wallet_transfers where idempotency_key='lim-key-0003');
select 'L4 max 5000000 (N50,000): ' || send_money_by_uid(:'C', :'uida', 5000000, 'lim-key-0004')::text;
select 'L4 fee: ' || (select fee_kobo from wallet_transfers where idempotency_key='lim-key-0004');
select 'L4 C after three sends = 20000000 - 52500 - 525000 - 5250000 => ' || (select available_balance_kobo from wallets where user_id=:'C');
select 'L4 A gained full amounts (50000+500000+5000000): ' || ((select available_balance_kobo from wallets where user_id=:'A') - :a0);
select 'L5 begin above-max 5000100 (N50,001)';
select 'L5 result: ' || send_money_by_uid(:'C', :'uida', 5000100, 'lim-key-0005')::text;
select 'L5b huge: ' || send_money_by_uid(:'C', :'uida', 50000000, 'lim-key-0006')::text;
select 'L5 after: transfers+' || ((select count(*) from wallet_transfers) - :t0) || ' (expect 3) C=' || (select available_balance_kobo from wallets where user_id=:'C');
-- Idempotency: repeat of the N5,000 request moves nothing
select available_balance_kobo as c1 from wallets where user_id = :'C' \gset
select available_balance_kobo as a1 from wallets where user_id = :'A' \gset
select count(*) as n1 from notifications \gset
select 'L6 repeat key: ' || send_money_by_uid(:'C', :'uida', 500000, 'lim-key-0003')::text;
select 'L6 unchanged: C=' || ((select available_balance_kobo from wallets where user_id=:'C') = :c1) || ' A=' || ((select available_balance_kobo from wallets where user_id=:'A') = :a1) || ' notifs+' || ((select count(*) from notifications) - :n1);
-- Insufficient balance for amount + fee: N5,249.99 cannot send N5,000 (needs N5,250)
insert into wallets(user_id,available_balance_kobo) values (:'C',524999) on conflict (user_id) do update set available_balance_kobo=excluded.available_balance_kobo;
select count(*) as n2 from notifications \gset
select count(*) as t2 from wallet_transfers \gset
select count(*) as l2 from wallet_ledger \gset
select 'L7 begin insufficient for amount+fee';
select 'L7 result: ' || send_money_by_uid(:'C', :'uida', 500000, 'lim-key-0007')::text;
select 'L7 nothing moved: C=' || (select available_balance_kobo from wallets where user_id=:'C') || ' transfers+' || ((select count(*) from wallet_transfers) - :t2) || ' ledger+' || ((select count(*) from wallet_ledger) - :l2) || ' notifs+' || ((select count(*) from notifications) - :n2);
-- Exactly enough (N5,250) succeeds and leaves 0, never negative; a further send is rejected at 0
insert into wallets(user_id,available_balance_kobo) values (:'C',525000) on conflict (user_id) do update set available_balance_kobo=excluded.available_balance_kobo;
select 'L8 exact balance: ' || send_money_by_uid(:'C', :'uida', 500000, 'lim-key-0008')::text;
select 'L8 C balance now: ' || (select available_balance_kobo from wallets where user_id=:'C');
select 'L9 begin at zero';
select 'L9 result: ' || send_money_by_uid(:'C', :'uida', 50000, 'lim-key-0009')::text;
select 'L9 C balance still: ' || (select available_balance_kobo from wallets where user_id=:'C') || ' negative wallets=' || (select count(*) from wallets where available_balance_kobo < 0 or reserved_balance_kobo < 0);

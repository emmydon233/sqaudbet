-- Extra throwaway stubs for the Pool refund tests (run after accept-challenge-stubs.sql).
-- NEVER run against production.
alter table public.matches add column if not exists updated_at timestamptz default now();
create table public.pool_game_sessions (
  match_id uuid primary key references public.matches(id),
  game_state jsonb not null default '{}'::jsonb,
  settlement_status text not null default 'pending',
  winner_id uuid, end_reason text,
  player1_last_seen timestamptz, player2_last_seen timestamptz,
  player1_disconnected_at timestamptz, player2_disconnected_at timestamptz,
  disconnect_deadline timestamptz, started_at timestamptz,
  state_version bigint not null default 0, turn_number bigint not null default 0,
  updated_at timestamptz not null default now());
create table public.wallet_transactions (
  id uuid primary key default gen_random_uuid(), user_id uuid not null,
  transaction_type text not null, amount_kobo bigint not null, status text not null,
  reference text not null unique, description text, metadata jsonb);
do $$ begin create role service_role; exception when duplicate_object then null; end $$;

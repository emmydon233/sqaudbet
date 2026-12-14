-- Throwaway-database stubs that mimic only the columns the function touches.
-- NEVER run against production. Used by tests/accept-challenge-balance.test.cjs.
create extension if not exists pgcrypto;
create schema if not exists auth;
create or replace function auth.uid() returns uuid language sql stable as
$$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create table public.wallets (
  user_id uuid primary key,
  available_balance_kobo bigint not null default 0 check (available_balance_kobo >= 0),
  reserved_balance_kobo bigint not null default 0 check (reserved_balance_kobo >= 0),
  updated_at timestamptz not null default now());
create table public.wallet_ledger (
  id uuid primary key default gen_random_uuid(), user_id uuid not null,
  reference text not null unique, entry_type text not null,
  amount_kobo bigint not null check (amount_kobo > 0), description text not null);
create table public.platform_earnings (
  id uuid primary key default gen_random_uuid(), source_reference text unique,
  amount_kobo bigint, description text);
create table public.challenges (
  id uuid primary key default gen_random_uuid(), sender_id uuid, recipient_id uuid,
  game text, stake_amount numeric, status text default 'pending');
create table public.matches (
  id uuid primary key default gen_random_uuid(), challenge_id uuid unique,
  player1_id uuid, player2_id uuid, game text, stake_amount numeric, status text);
do $$ begin create role anon; exception when duplicate_object then null; end $$;
do $$ begin create role authenticated; exception when duplicate_object then null; end $$;

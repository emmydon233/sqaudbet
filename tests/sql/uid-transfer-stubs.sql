-- Throwaway stubs for UID/username/transfer tests (run after accept-challenge-stubs.sql).
-- NEVER run against production.
do $$ begin create role service_role; exception when duplicate_object then null; end $$;
create table auth.users (id uuid primary key);
create table public.profiles (id uuid primary key, username text not null unique, state text, city text, created_at timestamptz default now());
insert into public.profiles(id,username) values
 ('00000000-0000-0000-0000-00000000000a','Emmy'),
 ('00000000-0000-0000-0000-00000000000b','tunde_9'),
 ('00000000-0000-0000-0000-00000000000c','ada');
insert into auth.users select id from public.profiles;

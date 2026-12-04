-- BellForge 1.0.25: push notifications for challenge invites, friend requests and challenge joins.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.
-- After it runs, the last query shows the webhook secret to paste into the push function's secrets.

-- Phones that can receive push, one row per phone.
create table if not exists public.device_tokens (
  token text primary key,
  user_id uuid not null references public.profiles(id) on delete cascade,
  platform text not null check (platform in ('ios','android')),
  updated_at timestamptz not null default now()
);
create index if not exists device_tokens_user_idx on public.device_tokens (user_id);
alter table public.device_tokens enable row level security;
-- Nobody reads or writes this table directly from the app; only the two functions below and the push server.
revoke all on public.device_tokens from anon, authenticated;

-- Save this phone for the signed-in person. A phone moves to whoever signed in on it last.
create or replace function public.register_device(p_token text, p_platform text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_token is null or length(p_token) > 400 or p_platform not in ('ios','android') then return; end if;
  insert into device_tokens (token, user_id, platform, updated_at) values (p_token, auth.uid(), p_platform, now())
  on conflict (token) do update set user_id = excluded.user_id, platform = excluded.platform, updated_at = now();
end $$;
create or replace function public.unregister_device(p_token text) returns void
language sql security definer set search_path = public as $$
  delete from device_tokens where token = p_token and user_id = auth.uid();
$$;
revoke all on function public.register_device(text,text) from anon;
revoke all on function public.unregister_device(text) from anon;
grant execute on function public.register_device(text,text) to authenticated;
grant execute on function public.unregister_device(text) to authenticated;

-- Where to send events, kept out of the API.
create extension if not exists pg_net;
create schema if not exists private;
revoke all on schema private from anon, authenticated;
create table if not exists private.push_config (
  id int primary key default 1 check (id = 1),
  url text not null,
  secret text not null
);
insert into private.push_config (url, secret)
values ('https://kwxwcuvsaldmebqfxwxy.supabase.co/functions/v1/push', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
on conflict (id) do nothing;

-- Tell the push function when something happens. Never blocks the change itself.
create or replace function private.push_event() returns trigger
language plpgsql security definer set search_path = public, private as $$
declare cfg private.push_config%rowtype;
begin
  select * into cfg from private.push_config where id = 1;
  if cfg.url is null then return new; end if;
  perform net.http_post(
    url := cfg.url,
    body := jsonb_build_object('table', tg_table_name, 'type', tg_op, 'record', to_jsonb(new),
                               'old_record', case when tg_op = 'UPDATE' then to_jsonb(old) else null end),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-bf-secret', cfg.secret),
    timeout_milliseconds := 5000);
  return new;
exception when others then
  return new;
end $$;

drop trigger if exists push_invite on public.challenge_invites;
create trigger push_invite after insert on public.challenge_invites
  for each row execute function private.push_event();
drop trigger if exists push_friend on public.friendships;
create trigger push_friend after insert or update of status on public.friendships
  for each row execute function private.push_event();
drop trigger if exists push_join on public.challenge_members;
create trigger push_join after insert on public.challenge_members
  for each row execute function private.push_event();

-- Copy this value into Edge Functions > Secrets as PUSH_WEBHOOK_SECRET.
select secret as push_webhook_secret from private.push_config;

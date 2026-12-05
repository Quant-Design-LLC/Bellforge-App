-- BellForge 1.0.26: friend activity and kudos alerts, weekly league recap, friend suggestions, team battles.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.
-- Needs migrate-1.0.25.sql (push) to have run first.

-- 1) Which alerts each person wants. No row means everything is on.
create table if not exists public.notif_prefs (
  user_id uuid primary key default auth.uid() references public.profiles(id) on delete cascade,
  friend_workouts boolean not null default true,
  kudos boolean not null default true,
  weekly boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.notif_prefs enable row level security;
drop policy if exists "own prefs read" on public.notif_prefs;
create policy "own prefs read" on public.notif_prefs for select to authenticated using (user_id = auth.uid());
drop policy if exists "own prefs add" on public.notif_prefs;
create policy "own prefs add" on public.notif_prefs for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "own prefs change" on public.notif_prefs;
create policy "own prefs change" on public.notif_prefs for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke all on public.notif_prefs from anon;
grant select, insert, update on public.notif_prefs to authenticated;

-- 2) What the push server already sent, so nobody gets spammed. Only the push server can read it.
create table if not exists public.push_log (
  id bigint generated always as identity primary key,
  recipient uuid not null references public.profiles(id) on delete cascade,
  kind text not null,
  ref text,
  created_at timestamptz not null default now()
);
create index if not exists push_log_recipient_idx on public.push_log (recipient, created_at desc);
alter table public.push_log enable row level security;
revoke all on public.push_log from anon, authenticated;

-- 3) Tell the push server when a friend finishes a workout or someone gives kudos.
drop trigger if exists push_activity on public.activities;
create trigger push_activity after insert on public.activities
  for each row when (new.kind = 'workout') execute function private.push_event();
drop trigger if exists push_kudos on public.activity_kudos;
create trigger push_kudos after insert on public.activity_kudos
  for each row execute function private.push_event();

-- 4) Weekly league recap: Sundays at 23:00 UTC (6 pm New York).
create extension if not exists pg_cron with schema pg_catalog;
select cron.unschedule(jobid) from cron.job where jobname = 'bellforge-weekly';
select cron.schedule('bellforge-weekly', '0 23 * * 0', $cron$
  select net.http_post(
    url := (select url from private.push_config where id = 1),
    body := '{"table":"weekly","type":"CRON"}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-bf-secret', (select secret from private.push_config where id = 1)),
    timeout_milliseconds := 60000);
$cron$);

-- 5) People you may know: friends of your friends, and people in your challenges.
create or replace function public.friend_suggestions()
returns table (id uuid, username text, display_name text, avatar text, level smallint, mutual int, shared int)
language sql stable security definer set search_path = public as $$
  with me as (select auth.uid() as uid),
  linked as (  -- anyone you already have a friendship row with, pending or accepted
    select case when f.requester = (select uid from me) then f.addressee else f.requester end as pid
    from friendships f where (select uid from me) in (f.requester, f.addressee)),
  accepted as (
    select case when f.requester = (select uid from me) then f.addressee else f.requester end as pid
    from friendships f where f.status = 'accepted' and (select uid from me) in (f.requester, f.addressee)),
  fof as (
    select case when f.requester = a.pid then f.addressee else f.requester end as pid, count(*)::int as n
    from friendships f join accepted a on a.pid in (f.requester, f.addressee)
    where f.status = 'accepted' group by 1),
  cochal as (
    select m2.user_id as pid, count(distinct m2.challenge_id)::int as n
    from challenge_members m1 join challenge_members m2 on m2.challenge_id = m1.challenge_id
    where m1.user_id = (select uid from me) group by 1),
  cand as (
    select pid, sum(mutual)::int as mutual, sum(shared)::int as shared
    from (select pid, n as mutual, 0 as shared from fof union all select pid, 0, n from cochal) x group by pid)
  select p.id, p.username, p.display_name, p.avatar, p.level, c.mutual, c.shared
  from cand c join profiles p on p.id = c.pid
  where (select uid from me) is not null
    and c.pid <> (select uid from me)
    and c.pid not in (select pid from linked)
    and not exists (select 1 from blocks b
      where (b.blocker = (select uid from me) and b.blocked = c.pid) or (b.blocker = c.pid and b.blocked = (select uid from me)))
  order by c.mutual * 2 + c.shared desc, p.created_at desc
  limit 10;
$$;
revoke all on function public.friend_suggestions() from anon;
grant execute on function public.friend_suggestions() to authenticated;

-- 6) Team battles: each member is on team 1 or team 2.
alter table public.challenge_members add column if not exists team smallint;
alter table public.challenge_members drop constraint if exists challenge_members_team_check;
alter table public.challenge_members add constraint challenge_members_team_check check (team is null or team in (1, 2));

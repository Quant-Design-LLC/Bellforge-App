-- BellForge 1.0.22: report and block other people (required by Apple and Google for public profiles).
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.

-- Blocks: one row per "I blocked them". Either direction hides the two people from each other.
create table if not exists public.blocks (
  blocker uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  blocked uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
alter table public.blocks enable row level security;
drop policy if exists "see own blocks" on public.blocks;
create policy "see own blocks" on public.blocks for select to authenticated using (blocker = auth.uid());
drop policy if exists "block someone" on public.blocks;
create policy "block someone" on public.blocks for insert to authenticated with check (blocker = auth.uid());
drop policy if exists "unblock someone" on public.blocks;
create policy "unblock someone" on public.blocks for delete to authenticated using (blocker = auth.uid());

create or replace function public.is_blocked_between(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from blocks x where (x.blocker = a and x.blocked = b) or (x.blocker = b and x.blocked = a));
$$;
revoke all on function public.is_blocked_between(uuid,uuid) from anon;

-- Blocked people disappear for each other: profiles, posts, friend requests and challenge invites.
drop policy if exists "hide blocked profiles" on public.profiles;
create policy "hide blocked profiles" on public.profiles as restrictive for select to authenticated
  using (not public.is_blocked_between(auth.uid(), id));
drop policy if exists "hide blocked activity" on public.activities;
create policy "hide blocked activity" on public.activities as restrictive for select to authenticated
  using (not public.is_blocked_between(auth.uid(), user_id));
drop policy if exists "no requests across blocks" on public.friendships;
create policy "no requests across blocks" on public.friendships as restrictive for insert to authenticated
  with check (not public.is_blocked_between(requester, addressee));
drop policy if exists "no invites across blocks" on public.challenge_invites;
create policy "no invites across blocks" on public.challenge_invites as restrictive for insert to authenticated
  with check (not public.is_blocked_between(inviter, invitee));

-- Reports: anyone signed in can report a person. Only the reporter can read their own reports;
-- you (the owner) review them in Supabase: Table Editor > reports. Act on each within 24 hours.
create table if not exists public.reports (
  id bigint generated always as identity primary key,
  reporter uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  reported uuid not null references public.profiles(id) on delete cascade,
  reason text not null check (length(reason) <= 60),
  details text check (details is null or length(details) <= 500),
  status text not null default 'open' check (status in ('open','actioned','dismissed')),
  created_at timestamptz not null default now()
);
create index if not exists reports_open_idx on public.reports (created_at desc) where status = 'open';
alter table public.reports enable row level security;
drop policy if exists "file a report" on public.reports;
create policy "file a report" on public.reports for insert to authenticated
  with check (reporter = auth.uid() and reporter <> reported and status = 'open');
drop policy if exists "see own reports" on public.reports;
create policy "see own reports" on public.reports for select to authenticated using (reporter = auth.uid());

revoke all on public.blocks, public.reports from anon;
grant select, insert, delete on public.blocks to authenticated;
grant select, insert on public.reports to authenticated;

-- BellForge database setup (version 1.0.13)
-- Paste this whole file into Supabase > SQL Editor > New query, then click Run.
-- Safe to run again: it only creates what is missing and replaces the policies.

-- ---------- Profiles (one per account; usernames are public to signed-in users) ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique check (username ~ '^[a-z0-9_]{3,20}$'),
  display_name text not null default '' check (char_length(display_name) <= 30),
  level smallint not null default 1 check (level between 1 and 3),
  created_at timestamptz not null default now()
);

-- ---------- Friendships (request -> accept) ----------
create table if not exists public.friendships (
  requester uuid not null references public.profiles(id) on delete cascade,
  addressee uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  primary key (requester, addressee),
  check (requester <> addressee)
);
create unique index if not exists friendships_pair_idx
  on public.friendships (least(requester, addressee), greatest(requester, addressee));

-- ---------- Activity feed (what friends see) ----------
create table if not exists public.activities (
  id bigint generated always as identity primary key,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  kind text not null default 'workout' check (kind in ('workout','challenge','joined')),
  title text not null check (char_length(title) <= 120),
  minutes int check (minutes between 0 and 600),
  created_at timestamptz not null default now()
);
create index if not exists activities_user_time_idx on public.activities (user_id, created_at desc);

-- ---------- Shared challenges ----------
create table if not exists public.challenges (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  metric text not null check (metric ~ '^[a-z]{2,20}$'),
  rule jsonb not null default '{}'::jsonb check (octet_length(rule::text) < 2000),
  target int check (target between 1 and 100000),
  days int not null check (days between 1 and 90),
  start_date date not null default current_date,
  stake text check (char_length(stake) <= 60),
  created_at timestamptz not null default now()
);
create table if not exists public.challenge_members (
  challenge_id uuid not null references public.challenges(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  score int not null default 0 check (score between 0 and 1000000),
  joined_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (challenge_id, user_id)
);

-- ---------- Cloud backup of each person's training history (only they can read it) ----------
create table if not exists public.backups (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  data jsonb not null check (octet_length(data::text) < 1000000),
  updated_at timestamptz not null default now()
);

-- ---------- Helper checks (run with owner rights so policies don't loop) ----------
create or replace function public.is_friend(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from friendships f where f.status = 'accepted'
    and ((f.requester = a and f.addressee = b) or (f.requester = b and f.addressee = a)));
$$;
create or replace function public.is_member(cid uuid, uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from challenge_members m where m.challenge_id = cid and m.user_id = uid);
$$;
create or replace function public.can_join(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from challenges c where c.id = cid
    and (c.owner = auth.uid() or is_friend(auth.uid(), c.owner)));
$$;

-- Lets the sign-up screen check a username before the account exists. Returns only true/false.
create or replace function public.username_available(u text) returns boolean
language sql stable security definer set search_path = public as $$
  select u ~ '^[a-z0-9_]{3,20}$' and not exists (select 1 from profiles p where p.username = u);
$$;
grant execute on function public.username_available(text) to anon, authenticated;

-- Lets a signed-in person delete their own account and everything attached to it.
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  delete from auth.users where id = auth.uid();
end;
$$;
revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
revoke all on function public.is_friend(uuid,uuid) from anon;
revoke all on function public.is_member(uuid,uuid) from anon;
revoke all on function public.can_join(uuid) from anon;

-- ---------- Row level security ----------
alter table public.profiles enable row level security;
alter table public.friendships enable row level security;
alter table public.activities enable row level security;
alter table public.challenges enable row level security;
alter table public.challenge_members enable row level security;
alter table public.backups enable row level security;

drop policy if exists "profiles readable by signed-in users" on public.profiles;
create policy "profiles readable by signed-in users" on public.profiles for select to authenticated using (true);
drop policy if exists "create own profile" on public.profiles;
create policy "create own profile" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "edit own profile" on public.profiles;
create policy "edit own profile" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "see own friendships" on public.friendships;
create policy "see own friendships" on public.friendships for select to authenticated using (auth.uid() in (requester, addressee));
drop policy if exists "send friend request" on public.friendships;
create policy "send friend request" on public.friendships for insert to authenticated with check (requester = auth.uid() and status = 'pending');
drop policy if exists "accept friend request" on public.friendships;
create policy "accept friend request" on public.friendships for update to authenticated using (addressee = auth.uid()) with check (addressee = auth.uid() and status = 'accepted');
drop policy if exists "remove friendship" on public.friendships;
create policy "remove friendship" on public.friendships for delete to authenticated using (auth.uid() in (requester, addressee));

drop policy if exists "see own and friends activity" on public.activities;
create policy "see own and friends activity" on public.activities for select to authenticated using (user_id = auth.uid() or public.is_friend(auth.uid(), user_id));
drop policy if exists "post own activity" on public.activities;
create policy "post own activity" on public.activities for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "delete own activity" on public.activities;
create policy "delete own activity" on public.activities for delete to authenticated using (user_id = auth.uid());

drop policy if exists "see challenges" on public.challenges;
create policy "see challenges" on public.challenges for select to authenticated
  using (owner = auth.uid() or public.is_member(id, auth.uid()) or public.is_friend(auth.uid(), owner));
drop policy if exists "create challenge" on public.challenges;
create policy "create challenge" on public.challenges for insert to authenticated with check (owner = auth.uid());
drop policy if exists "delete own challenge" on public.challenges;
create policy "delete own challenge" on public.challenges for delete to authenticated using (owner = auth.uid());

drop policy if exists "see challenge members" on public.challenge_members;
create policy "see challenge members" on public.challenge_members for select to authenticated using (public.is_member(challenge_id, auth.uid()));
drop policy if exists "join challenge" on public.challenge_members;
create policy "join challenge" on public.challenge_members for insert to authenticated with check (user_id = auth.uid() and public.can_join(challenge_id));
drop policy if exists "update own score" on public.challenge_members;
create policy "update own score" on public.challenge_members for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "leave challenge" on public.challenge_members;
create policy "leave challenge" on public.challenge_members for delete to authenticated using (user_id = auth.uid());

drop policy if exists "own backup" on public.backups;
create policy "own backup" on public.backups for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Signed-out visitors get nothing.
revoke all on public.profiles, public.friendships, public.activities, public.challenges, public.challenge_members, public.backups from anon;

-- 1.0.19: friends' progress and challenge race charts (same as migrate-1.0.19.sql)
alter table public.profiles add column if not exists xp integer not null default 0 check (xp >= 0);
alter table public.profiles add column if not exists xp_week integer not null default 0 check (xp_week >= 0);
alter table public.profiles add column if not exists week_start date;
alter table public.profiles add column if not exists streak integer not null default 0 check (streak >= 0);
alter table public.profiles add column if not exists workouts integer not null default 0 check (workouts >= 0);
alter table public.profiles add column if not exists week_workouts integer not null default 0 check (week_workouts >= 0);
alter table public.profiles add column if not exists last_workout date;
alter table public.challenge_members add column if not exists daily jsonb not null default '{}'::jsonb;
alter table public.profiles add column if not exists avatar text check (avatar is null or length(avatar) <= 60000);

-- 1.0.20: invite friends to a challenge from inside the app (same as migrate-1.0.20.sql)

create table if not exists public.challenge_invites (
  challenge_id uuid not null references public.challenges(id) on delete cascade,
  invitee uuid not null references public.profiles(id) on delete cascade,
  inviter uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','declined')),
  created_at timestamptz not null default now(),
  primary key (challenge_id, invitee)
);
create index if not exists challenge_invites_invitee_idx on public.challenge_invites (invitee);

-- Helper check (runs with owner rights so policies don't loop)
create or replace function public.is_invited(cid uuid, uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from challenge_invites i where i.challenge_id = cid and i.invitee = uid);
$$;
revoke all on function public.is_invited(uuid,uuid) from anon;

-- An invited person can see and join the challenge even if they aren't friends with the person who started it.
create or replace function public.can_join(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from challenges c where c.id = cid
    and (c.owner = auth.uid() or is_friend(auth.uid(), c.owner) or is_invited(cid, auth.uid())));
$$;
drop policy if exists "see challenges" on public.challenges;
create policy "see challenges" on public.challenges for select to authenticated
  using (owner = auth.uid() or public.is_member(id, auth.uid()) or public.is_friend(auth.uid(), owner) or public.is_invited(id, auth.uid()));

alter table public.challenge_invites enable row level security;
-- You see invites you sent or received.
drop policy if exists "see own invites" on public.challenge_invites;
create policy "see own invites" on public.challenge_invites for select to authenticated
  using (auth.uid() in (inviter, invitee));
-- You can invite a friend to a challenge you're in.
drop policy if exists "invite a friend" on public.challenge_invites;
create policy "invite a friend" on public.challenge_invites for insert to authenticated
  with check (inviter = auth.uid() and status = 'pending' and invitee <> auth.uid()
    and public.is_member(challenge_id, auth.uid()) and public.is_friend(auth.uid(), invitee));
-- The invited person can decline.
drop policy if exists "decline invite" on public.challenge_invites;
create policy "decline invite" on public.challenge_invites for update to authenticated
  using (invitee = auth.uid()) with check (invitee = auth.uid() and status = 'declined');
-- Either side can remove it (the app removes it once the person joins).
drop policy if exists "remove invite" on public.challenge_invites;
create policy "remove invite" on public.challenge_invites for delete to authenticated
  using (auth.uid() in (inviter, invitee));

revoke all on public.challenge_invites from anon;
grant select, insert, update, delete on public.challenge_invites to authenticated;

-- 1.0.21: public profiles (same as migrate-1.0.21.sql)

alter table public.profiles add column if not exists is_public boolean not null default false;
alter table public.profiles add column if not exists bio text check (bio is null or length(bio) <= 160);
create index if not exists profiles_public_week_idx on public.profiles (xp_week desc) where is_public;

create or replace function public.is_public(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select p.is_public from profiles p where p.id = uid), false);
$$;
revoke all on function public.is_public(uuid) from anon;

-- Anyone signed in can see the finished workouts of people who chose a public profile (shown on their profile page).
drop policy if exists "see public workouts" on public.activities;
create policy "see public workouts" on public.activities for select to authenticated
  using (kind = 'workout' and public.is_public(user_id));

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

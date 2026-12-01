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

-- BellForge 1.0.23: build your own workouts, share them, discover and follow creators.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.

-- Workouts people build and share. Private workouts never leave the phone; only shared ones are stored here.
create table if not exists public.user_workouts (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  code text not null unique default upper(substr(md5(random()::text || clock_timestamp()::text), 1, 6)),
  name text not null check (char_length(name) between 1 and 40),
  notes text check (notes is null or char_length(notes) <= 400),
  data jsonb not null check (pg_column_size(data) < 8000),
  visibility text not null default 'friends' check (visibility in ('friends','public')),
  author_name text,
  author_username text,
  done_count int not null default 0,
  save_count int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists user_workouts_owner_idx on public.user_workouts (owner);
create index if not exists user_workouts_public_idx on public.user_workouts (done_count desc, created_at desc) where visibility = 'public';

-- The server fills in the author and protects the counters, code and owner.
create or replace function public.user_workouts_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if current_setting('bf.counting', true) = '1' then return new; end if;
  select display_name, username into new.author_name, new.author_username from profiles where id = new.owner;
  if tg_op = 'INSERT' then
    new.done_count := 0; new.save_count := 0; new.created_at := now();
  else
    new.owner := old.owner; new.code := old.code; new.created_at := old.created_at;
    new.done_count := old.done_count; new.save_count := old.save_count;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists user_workouts_stamp on public.user_workouts;
create trigger user_workouts_stamp before insert or update on public.user_workouts
  for each row execute function public.user_workouts_stamp();

alter table public.user_workouts enable row level security;
drop policy if exists "see shared workouts" on public.user_workouts;
create policy "see shared workouts" on public.user_workouts for select to authenticated
  using (owner = auth.uid() or visibility = 'public' or (visibility = 'friends' and public.is_friend(auth.uid(), owner)));
drop policy if exists "guests see public workouts" on public.user_workouts;
create policy "guests see public workouts" on public.user_workouts for select to anon
  using (visibility = 'public');
drop policy if exists "hide blocked workouts" on public.user_workouts;
create policy "hide blocked workouts" on public.user_workouts as restrictive for select to authenticated
  using (not public.is_blocked_between(auth.uid(), owner));
drop policy if exists "share a workout" on public.user_workouts;
create policy "share a workout" on public.user_workouts for insert to authenticated with check (owner = auth.uid());
drop policy if exists "edit own workout" on public.user_workouts;
create policy "edit own workout" on public.user_workouts for update to authenticated using (owner = auth.uid()) with check (owner = auth.uid());
drop policy if exists "delete own workout" on public.user_workouts;
create policy "delete own workout" on public.user_workouts for delete to authenticated using (owner = auth.uid());
revoke all on public.user_workouts from anon;
grant select on public.user_workouts to anon;
grant select, insert, update, delete on public.user_workouts to authenticated;

-- Who saved or finished a shared workout (one of each per person), for the counts on each workout.
create table if not exists public.workout_marks (
  workout_id uuid not null references public.user_workouts(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  kind text not null check (kind in ('done','save')),
  created_at timestamptz not null default now(),
  primary key (workout_id, user_id, kind)
);
alter table public.workout_marks enable row level security;
drop policy if exists "see own marks" on public.workout_marks;
create policy "see own marks" on public.workout_marks for select to authenticated using (user_id = auth.uid());
drop policy if exists "mark a workout" on public.workout_marks;
create policy "mark a workout" on public.workout_marks for insert to authenticated
  with check (user_id = auth.uid() and exists (select 1 from public.user_workouts w where w.id = workout_id));
drop policy if exists "unmark a workout" on public.workout_marks;
create policy "unmark a workout" on public.workout_marks for delete to authenticated using (user_id = auth.uid());
revoke all on public.workout_marks from anon;
grant select, insert, delete on public.workout_marks to authenticated;

create or replace function public.workout_marks_count() returns trigger
language plpgsql security definer set search_path = public as $$
declare wid uuid := coalesce(new.workout_id, old.workout_id); k text := coalesce(new.kind, old.kind);
begin
  perform set_config('bf.counting', '1', true);
  if k = 'done' then
    update user_workouts set done_count = (select count(*) from workout_marks where workout_id = wid and kind = 'done') where id = wid;
  else
    update user_workouts set save_count = (select count(*) from workout_marks where workout_id = wid and kind = 'save') where id = wid;
  end if;
  perform set_config('bf.counting', '', true);
  return null;
end $$;
drop trigger if exists workout_marks_count on public.workout_marks;
create trigger workout_marks_count after insert or delete on public.workout_marks
  for each row execute function public.workout_marks_count();

-- Following creators: one-way, no approval needed.
create table if not exists public.follows (
  follower uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  followee uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (follower, followee),
  check (follower <> followee)
);
create index if not exists follows_followee_idx on public.follows (followee);
alter table public.follows enable row level security;
drop policy if exists "see own follows" on public.follows;
create policy "see own follows" on public.follows for select to authenticated using (follower = auth.uid() or followee = auth.uid());
drop policy if exists "follow someone" on public.follows;
create policy "follow someone" on public.follows for insert to authenticated
  with check (follower = auth.uid() and not public.is_blocked_between(follower, followee));
drop policy if exists "unfollow someone" on public.follows;
create policy "unfollow someone" on public.follows for delete to authenticated using (follower = auth.uid());
revoke all on public.follows from anon;
grant select, insert, delete on public.follows to authenticated;

create or replace function public.follower_count(who uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from follows where followee = who;
$$;
revoke all on function public.follower_count(uuid) from anon;
grant execute on function public.follower_count(uuid) to authenticated;

-- Blocking someone also ends following in both directions.
create or replace function public.blocks_unfollow() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from follows where (follower = new.blocker and followee = new.blocked) or (follower = new.blocked and followee = new.blocker);
  return new;
end $$;
drop trigger if exists blocks_unfollow on public.blocks;
create trigger blocks_unfollow after insert on public.blocks for each row execute function public.blocks_unfollow();

-- New activity type for "created a workout" posts in the friends feed.
alter table public.activities drop constraint if exists activities_kind_check;
alter table public.activities add constraint activities_kind_check check (kind in ('workout','challenge','joined','created'));

-- Kudos: one reaction per person on a friend's post (fire, muscle or clap). No typing, so nothing to moderate.
create table if not exists public.activity_kudos (
  activity_id bigint not null references public.activities(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  emoji text not null check (emoji in ('fire','muscle','clap')),
  created_at timestamptz not null default now(),
  primary key (activity_id, user_id)
);
create index if not exists activity_kudos_user_idx on public.activity_kudos (user_id);
alter table public.activity_kudos enable row level security;
drop policy if exists "see kudos" on public.activity_kudos;
create policy "see kudos" on public.activity_kudos for select to authenticated
  using (exists (select 1 from public.activities a where a.id = activity_id));
drop policy if exists "give kudos" on public.activity_kudos;
create policy "give kudos" on public.activity_kudos for insert to authenticated
  with check (user_id = auth.uid() and exists (select 1 from public.activities a where a.id = activity_id and a.user_id <> auth.uid()));
drop policy if exists "change kudos" on public.activity_kudos;
create policy "change kudos" on public.activity_kudos for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "take back kudos" on public.activity_kudos;
create policy "take back kudos" on public.activity_kudos for delete to authenticated using (user_id = auth.uid());
revoke all on public.activity_kudos from anon;
grant select, insert, update, delete on public.activity_kudos to authenticated;

-- Funnel tracking: anonymous app steps (setup done, first workout, paywall seen, trial started).
-- The app can only add rows; nobody can read them from the app. You read them in the SQL Editor (see supabase/funnel.sql).
create table if not exists public.events (
  id bigint generated always as identity primary key,
  install_id text not null check (char_length(install_id) between 8 and 40),
  user_id uuid references auth.users(id) on delete set null,
  name text not null check (name ~ '^[a-z_]{2,40}$'),
  props jsonb not null default '{}'::jsonb check (pg_column_size(props) < 1000),
  created_at timestamptz not null default now()
);
create index if not exists events_name_time_idx on public.events (name, created_at);
create index if not exists events_install_idx on public.events (install_id);
alter table public.events enable row level security;
drop policy if exists "log an event" on public.events;
create policy "log an event" on public.events for insert to anon, authenticated
  with check (user_id is null or user_id = auth.uid());
revoke all on public.events from anon, authenticated;
grant insert on public.events to anon, authenticated;

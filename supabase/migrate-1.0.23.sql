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

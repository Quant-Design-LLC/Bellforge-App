-- BellForge 1.0.21: public profiles people can find, add as friends and compete with.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.
-- Profiles stay private unless the person turns on "Public profile" in Settings.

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

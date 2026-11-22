-- BellForge 1.0.19: share progress with friends and draw challenge race charts.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.
alter table public.profiles add column if not exists xp integer not null default 0 check (xp >= 0);
alter table public.profiles add column if not exists xp_week integer not null default 0 check (xp_week >= 0);
alter table public.profiles add column if not exists week_start date;
alter table public.profiles add column if not exists streak integer not null default 0 check (streak >= 0);
alter table public.profiles add column if not exists workouts integer not null default 0 check (workouts >= 0);
alter table public.profiles add column if not exists week_workouts integer not null default 0 check (week_workouts >= 0);
alter table public.profiles add column if not exists last_workout date;
alter table public.challenge_members add column if not exists daily jsonb not null default '{}'::jsonb;
-- Existing policies already cover these: signed-in users can read profiles, and each person can only update their own profile and their own challenge score.
-- Avatars: a built-in avatar id (like a:gorilla) or a small photo (about 30 KB).
alter table public.profiles add column if not exists avatar text check (avatar is null or length(avatar) <= 60000);

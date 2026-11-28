-- BellForge 1.0.20: invite friends to a challenge from inside the app.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.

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

-- BellForge 1.0.26 (part 2): kettlebell groups with a weekly league, group challenges and a group feed.
-- Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run more than once.
-- Needs migrate-1.0.25.sql and migrate-1.0.26.sql to have run first.

-- ---------- Tables ----------
create table if not exists public.groups (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 3 and 40),
  about text check (about is null or char_length(about) <= 200),
  emoji text not null default '🔔' check (char_length(emoji) between 1 and 8),
  visibility text not null default 'public' check (visibility in ('public','private')),
  code text not null unique default upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8)),
  member_count int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists groups_public_idx on public.groups (member_count desc, created_at desc) where visibility = 'public';
create index if not exists groups_owner_idx on public.groups (owner);

create table if not exists public.group_members (
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  role text not null default 'member' check (role in ('owner','member')),
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create index if not exists group_members_user_idx on public.group_members (user_id);

-- People the owner removed. They can't rejoin that group.
create table if not exists public.group_bans (
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (group_id, user_id)
);

-- A challenge can belong to a group: every member can see and join it.
alter table public.challenges add column if not exists group_id uuid references public.groups(id) on delete cascade;
create index if not exists challenges_group_idx on public.challenges (group_id) where group_id is not null;

-- Group alerts can be switched off in Settings.
alter table public.notif_prefs add column if not exists groups boolean not null default true;

-- ---------- Helper checks (run with owner rights so policies don't loop) ----------
create or replace function public.is_group_member(gid uuid, who uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from group_members m where m.group_id = gid and m.user_id = who);
$$;
create or replace function public.shares_group(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from group_members x join group_members y on y.group_id = x.group_id
                 where x.user_id = a and y.user_id = b);
$$;
revoke all on function public.is_group_member(uuid,uuid) from public, anon;
revoke all on function public.shares_group(uuid,uuid) from public, anon;
grant execute on function public.is_group_member(uuid,uuid) to authenticated;
grant execute on function public.shares_group(uuid,uuid) to authenticated;

-- ---------- The server protects the owner, invite code and member count ----------
create or replace function public.groups_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if current_setting('bf.counting', true) = '1' then return new; end if;
  if tg_op = 'INSERT' then
    if (select count(*) from groups g where g.owner = new.owner) >= 5 then
      raise exception 'You can run up to 5 groups. Delete one to start another.';
    end if;
    new.member_count := 0; new.created_at := now();
    new.code := upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));
  else
    new.id := old.id; new.owner := old.owner; new.code := old.code;
    new.member_count := old.member_count; new.created_at := old.created_at;
  end if;
  new.name := btrim(new.name);
  return new;
end $$;
drop trigger if exists groups_stamp on public.groups;
create trigger groups_stamp before insert or update on public.groups
  for each row execute function public.groups_stamp();

-- Whoever creates a group is its first member.
create or replace function public.groups_add_owner() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into group_members (group_id, user_id, role) values (new.id, new.owner, 'owner') on conflict do nothing;
  return null;
end $$;
drop trigger if exists groups_add_owner on public.groups;
create trigger groups_add_owner after insert on public.groups
  for each row execute function public.groups_add_owner();

-- Limits: 10 groups per person, 500 people per group.
create or replace function public.group_members_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from group_members where user_id = new.user_id) >= 10 then
    raise exception 'You can be in up to 10 groups. Leave one to join another.';
  end if;
  if (select count(*) from group_members where group_id = new.group_id) >= 500 then
    raise exception 'This group is full (500 people).';
  end if;
  new.joined_at := now();
  return new;
end $$;
drop trigger if exists group_members_check on public.group_members;
create trigger group_members_check before insert on public.group_members
  for each row execute function public.group_members_check();

create or replace function public.group_members_count() returns trigger
language plpgsql security definer set search_path = public as $$
declare gid uuid := coalesce(new.group_id, old.group_id);
begin
  perform set_config('bf.counting', '1', true);
  update groups set member_count = (select count(*) from group_members where group_id = gid) where id = gid;
  perform set_config('bf.counting', '', true);
  return null;
end $$;
drop trigger if exists group_members_count on public.group_members;
create trigger group_members_count after insert or delete on public.group_members
  for each row execute function public.group_members_count();

-- ---------- Joining, previews and removing people (all through these functions) ----------
-- What an invite link shows before you join.
create or replace function public.group_preview(p_code text)
returns table (id uuid, name text, emoji text, about text, visibility text, member_count int, owner uuid, code text)
language sql stable security definer set search_path = public as $$
  select g.id, g.name, g.emoji, g.about, g.visibility, g.member_count, g.owner, g.code
  from groups g
  where auth.uid() is not null and g.code = upper(btrim(p_code))
    and not public.is_blocked_between(auth.uid(), g.owner);
$$;

-- Join with the group's code (public groups show their code; private groups share it as an invite link).
create or replace function public.join_group(p_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare g groups%rowtype;
begin
  if auth.uid() is null then raise exception 'Sign in to join a group.'; end if;
  select * into g from groups where code = upper(btrim(p_code));
  if g.id is null then raise exception 'That group link doesn''t work anymore.'; end if;
  if exists (select 1 from group_bans b where b.group_id = g.id and b.user_id = auth.uid())
     or public.is_blocked_between(auth.uid(), g.owner) then
    raise exception 'You can''t join this group.';
  end if;
  insert into group_members (group_id, user_id, role) values (g.id, auth.uid(), 'member') on conflict do nothing;
  return g.id;
end $$;

-- The owner removes someone (and by default stops them rejoining).
create or replace function public.remove_group_member(p_group uuid, p_user uuid, p_ban boolean default true) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from groups where id = p_group and owner = auth.uid()) then
    raise exception 'Only the group owner can remove people.';
  end if;
  if p_user = auth.uid() then raise exception 'Owners can''t remove themselves. Delete the group instead.'; end if;
  delete from group_members where group_id = p_group and user_id = p_user;
  if p_ban then insert into group_bans (group_id, user_id) values (p_group, p_user) on conflict do nothing; end if;
end $$;

revoke all on function public.group_preview(text) from public, anon;
revoke all on function public.join_group(text) from public, anon;
revoke all on function public.remove_group_member(uuid,uuid,boolean) from public, anon;
grant execute on function public.group_preview(text) to authenticated;
grant execute on function public.join_group(text) to authenticated;
grant execute on function public.remove_group_member(uuid,uuid,boolean) to authenticated;

-- ---------- Row level security ----------
alter table public.groups enable row level security;
alter table public.group_members enable row level security;
alter table public.group_bans enable row level security;

drop policy if exists "see groups" on public.groups;
create policy "see groups" on public.groups for select to authenticated
  using (visibility = 'public' or owner = auth.uid() or public.is_group_member(id, auth.uid()));
drop policy if exists "hide blocked groups" on public.groups;
create policy "hide blocked groups" on public.groups as restrictive for select to authenticated
  using (not public.is_blocked_between(auth.uid(), owner));
drop policy if exists "create group" on public.groups;
create policy "create group" on public.groups for insert to authenticated with check (owner = auth.uid());
drop policy if exists "edit own group" on public.groups;
create policy "edit own group" on public.groups for update to authenticated using (owner = auth.uid()) with check (owner = auth.uid());
drop policy if exists "delete own group" on public.groups;
create policy "delete own group" on public.groups for delete to authenticated using (owner = auth.uid());

-- Members see each other. Joining goes through join_group(); leaving is a plain delete.
drop policy if exists "see group members" on public.group_members;
create policy "see group members" on public.group_members for select to authenticated
  using (public.is_group_member(group_id, auth.uid()));
drop policy if exists "leave group" on public.group_members;
create policy "leave group" on public.group_members for delete to authenticated
  using (user_id = auth.uid() and role <> 'owner');
-- group_bans: no policies, so only the functions above can touch it.

revoke all on public.groups, public.group_members, public.group_bans from anon;
grant select, insert, update, delete on public.groups to authenticated;
grant select, delete on public.group_members to authenticated;
revoke all on public.group_bans from authenticated;

-- Group mates see each other's workouts and posts (and can give kudos on them).
drop policy if exists "see group mates activity" on public.activities;
create policy "see group mates activity" on public.activities for select to authenticated
  using (public.shares_group(auth.uid(), user_id));

-- Group challenges: every member can see and join them, and only members can post one to the group.
create or replace function public.can_join(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from challenges c where c.id = cid
    and (c.owner = auth.uid() or is_friend(auth.uid(), c.owner) or is_invited(cid, auth.uid())
         or (c.group_id is not null and is_group_member(c.group_id, auth.uid()))));
$$;
drop policy if exists "see challenges" on public.challenges;
create policy "see challenges" on public.challenges for select to authenticated
  using (owner = auth.uid() or public.is_member(id, auth.uid()) or public.is_friend(auth.uid(), owner)
         or public.is_invited(id, auth.uid())
         or (group_id is not null and public.is_group_member(group_id, auth.uid())));
drop policy if exists "create challenge" on public.challenges;
create policy "create challenge" on public.challenges for insert to authenticated
  with check (owner = auth.uid() and (group_id is null or public.is_group_member(group_id, auth.uid())));

-- ---------- Push alerts ----------
-- Someone joins your group; someone posts a group challenge.
drop trigger if exists push_group_join on public.group_members;
create trigger push_group_join after insert on public.group_members
  for each row when (new.role = 'member') execute function private.push_event();
drop trigger if exists push_group_challenge on public.challenges;
create trigger push_group_challenge after insert on public.challenges
  for each row when (new.group_id is not null) execute function private.push_event();

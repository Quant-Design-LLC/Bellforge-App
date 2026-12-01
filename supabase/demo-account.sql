-- BellForge demo setup for App Store / Google Play review.
-- 1) In the app, create two accounts:  appreview@quant-design.com (username: appreview)  and  demobuddy@quant-design.com (username: demobuddy).
--    Use a password you will give Apple and Google in the review notes.
-- 2) Paste this into Supabase > SQL Editor > Run. It makes them friends, starts a challenge with both of them in it,
--    adds a few feed posts, and makes the buddy's profile public. Safe to run again.
do $$
declare a uuid; b uuid; c uuid;
begin
  select id into a from public.profiles where username = 'appreview';
  select id into b from public.profiles where username = 'demobuddy';
  if a is null or b is null then raise exception 'Create the appreview and demobuddy accounts in the app first'; end if;

  insert into public.friendships (requester, addressee, status) values (a, b, 'accepted')
    on conflict (requester, addressee) do update set status = 'accepted';
  update public.profiles set is_public = true, bio = 'Demo account for app review. Swings every morning.' where id = b;

  select id into c from public.challenges where owner = b and name = 'Review Swing Week';
  if c is null then
    insert into public.challenges (owner, name, metric, days, start_date) values (b, 'Review Swing Week', 'sessions', 14, current_date - 2) returning id into c;
  end if;
  insert into public.challenge_members (challenge_id, user_id, score) values (c, b, 3), (c, a, 1)
    on conflict (challenge_id, user_id) do nothing;

  if not exists (select 1 from public.activities where user_id = b) then
    insert into public.activities (user_id, kind, title, minutes, created_at) values
      (b, 'workout', 'Finished Iron Octopus', 24, now() - interval '20 hours'),
      (b, 'workout', 'Finished Swing Foundations', 18, now() - interval '2 days'),
      (b, 'challenge', 'Started Review Swing Week', null, now() - interval '2 days');
  end if;
end $$;

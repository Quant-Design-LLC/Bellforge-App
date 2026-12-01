-- BellForge funnel report. Paste into Supabase > SQL Editor > Run. Change the 30 to look at more or fewer days.
-- People (installs) who reached each step in the last 30 days, and what share of new installs that is.
with w as (select * from public.events where created_at > now() - interval '30 days'),
steps(step, ord) as (values ('first_open',1),('onboard_done',2),('signup',3),('first_finish',4),('paywall_view',5),('purchase',6))
select s.step,
       count(distinct w.install_id) as people,
       round(100.0 * count(distinct w.install_id) / nullif((select count(distinct install_id) from w where name = 'first_open'), 0), 1) as pct_of_installs
from steps s left join w on w.name = s.step
group by s.step, s.ord order by s.ord;

-- Where people see the paywall, and how often that turns into a trial or purchase:
-- select props->>'why' as from_screen, count(*) filter (where name='paywall_view') as views,
--        count(*) filter (where name='purchase') as purchases
-- from public.events where created_at > now() - interval '30 days' and name in ('paywall_view','purchase')
-- group by 1 order by views desc;

-- New installs per day:
-- select date(created_at) as day, count(*) from public.events where name = 'first_open' group by 1 order by 1 desc;

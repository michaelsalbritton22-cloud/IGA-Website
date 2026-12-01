-- IGA database security, Stage 1
--
-- Goals
--   * Turn on Row Level Security (RLS) on every table in the public schema.
--   * Keep the site publicly READABLE (leaderboard, players, courses, etc.).
--   * Remove policies that let anonymous visitors approve rounds / change points.
--   * Commissioners (public.is_commissioner()) can do everything.
--   * Signed-in active players get ONLY the narrow writes that the browser-side
--     auto-approval flow in round_submissions.html needs (see notes below).
--
-- Notes
--   * This migration changes access rules only. It does not modify or delete data.
--   * Stage 2 (planned): move the auto-approval logic into a server-side function so
--     members no longer need any direct write access to rounds / round_holes.
--   * Rollback: `alter table public.<name> disable row level security;` per table,
--     and re-create any dropped policy from the list in section 2.

-- ---------------------------------------------------------------------------
-- 1. Enable RLS on tables that currently have none
-- ---------------------------------------------------------------------------
alter table public."Championships"       enable row level security;
alter table public."Players"             enable row level security;
alter table public.course_holes          enable row level security;
alter table public.courses               enable row level security;
alter table public.folger_matches        enable row level security;
alter table public.folger_team_players   enable row level security;
alter table public.folger_teams          enable row level security;
alter table public.player_profiles       enable row level security;
alter table public.round_holes           enable row level security;
alter table public.round_participants    enable row level security;
alter table public.round_submissions     enable row level security;

-- ---------------------------------------------------------------------------
-- 2. Remove wide-open policies
-- ---------------------------------------------------------------------------
drop policy if exists "Allow IGA to finalize events"       on public.events_table;
drop policy if exists "Public can insert rounds"           on public.rounds;
drop policy if exists "Public can approve rounds"          on public.rounds;
drop policy if exists "Allow IGA to insert season points"  on public.season_points;
drop policy if exists "Allow IGA to read season points"    on public.season_points;
drop policy if exists "Allow IGA to update season points"  on public.season_points;

-- ---------------------------------------------------------------------------
-- 3. Public read access (site stays visible to logged-out visitors)
--    events_table, rounds, round_participants, season_requirements and seasons
--    already have public read policies.
-- ---------------------------------------------------------------------------
create policy "Public read" on public."Championships"     for select to anon, authenticated using (true);
create policy "Public read" on public."Players"           for select to anon, authenticated using (true);
create policy "Public read" on public.courses             for select to anon, authenticated using (true);
create policy "Public read" on public.course_holes        for select to anon, authenticated using (true);
create policy "Public read" on public.folger_matches      for select to anon, authenticated using (true);
create policy "Public read" on public.folger_team_players for select to anon, authenticated using (true);
create policy "Public read" on public.folger_teams        for select to anon, authenticated using (true);
create policy "Public read" on public.player_profiles     for select to anon, authenticated using (true);
create policy "Public read" on public.round_holes         for select to anon, authenticated using (true);
create policy "Public read" on public.season_points       for select to anon, authenticated using (true);

-- ---------------------------------------------------------------------------
-- 4. Commissioner full access (every table except `commissioners` itself)
-- ---------------------------------------------------------------------------
create policy "Commissioner full access" on public."Championships"      for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public."Players"            for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.courses              for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.course_holes         for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.events_table         for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.folger_matches       for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.folger_team_players  for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.folger_teams         for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.player_profiles      for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.round_holes          for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.round_participants   for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.round_submissions    for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.rounds               for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.season_points        for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.season_requirements  for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));
create policy "Commissioner full access" on public.seasons              for all to authenticated using ((select public.is_commissioner())) with check ((select public.is_commissioner()));

-- ---------------------------------------------------------------------------
-- 5. Narrow member access for the scorecard-submission / auto-approval flow
--    "Active player" = signed-in user linked to a Players row with Active = true.
-- ---------------------------------------------------------------------------

-- Scorecard submissions: members can see submissions (needed to match independent
-- scores), add their own, and move pending ones through the verification statuses.
create policy "Members read submissions" on public.round_submissions
    for select to authenticated
    using (exists (select 1 from public."Players" p
                   where p.auth_user_id = (select auth.uid()) and p."Active" = true));

create policy "Members insert own submissions" on public.round_submissions
    for insert to authenticated
    with check (submitted_by in (select p.player_id from public."Players" p
                                 where p.auth_user_id = (select auth.uid()) and p."Active" = true));

create policy "Members update open submissions" on public.round_submissions
    for update to authenticated
    using (status in ('Pending', 'Matched', 'Discrepancy')
           and exists (select 1 from public."Players" p
                       where p.auth_user_id = (select auth.uid()) and p."Active" = true))
    with check (status in ('Pending', 'Matched', 'Discrepancy', 'Approved'));

-- Rounds: members may only create / adjust / roll back rounds that are still
-- 'Pending'. Already-approved rounds (the league record) cannot be touched.
create policy "Members insert pending rounds" on public.rounds
    for insert to authenticated
    with check (approval_status = 'Pending'
                and exists (select 1 from public."Players" p
                            where p.auth_user_id = (select auth.uid()) and p."Active" = true));

create policy "Members update pending rounds" on public.rounds
    for update to authenticated
    using (approval_status = 'Pending'
           and exists (select 1 from public."Players" p
                       where p.auth_user_id = (select auth.uid()) and p."Active" = true))
    with check (approval_status in ('Pending', 'Approved'));

create policy "Members delete pending rounds" on public.rounds
    for delete to authenticated
    using (approval_status = 'Pending'
           and exists (select 1 from public."Players" p
                       where p.auth_user_id = (select auth.uid()) and p."Active" = true));

-- Hole scores: members may only add holes to a round that is still 'Pending'.
create policy "Members insert holes on pending rounds" on public.round_holes
    for insert to authenticated
    with check (exists (select 1 from public.rounds r
                        where r.id = round_holes.round_id and r.approval_status = 'Pending')
                and exists (select 1 from public."Players" p
                            where p.auth_user_id = (select auth.uid()) and p."Active" = true));

-- ---------------------------------------------------------------------------
-- 6. Defense in depth: anonymous visitors never need write privileges
-- ---------------------------------------------------------------------------
revoke insert, update, delete, truncate on all tables in schema public from anon;
alter default privileges in schema public revoke insert, update, delete, truncate on tables from anon;

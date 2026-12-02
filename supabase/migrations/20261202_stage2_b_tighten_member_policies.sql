-- IGA database security, Stage 2 (part B): tighten member access
--
-- APPLY ONLY AFTER:
--   1. part A (process_submission_group) is applied, and
--   2. the updated site (js/database.js calling the function) is deployed.
-- Applying this earlier would break scorecard auto-approval for the old site.
--
-- After this migration, signed-in members can no longer write rounds or hole scores at all,
-- and they can only see / add their own scorecard submissions. Rounds are created only by the
-- process_submission_group() function (verified, all-or-nothing) or by commissioners.
--
-- Rollback: re-create the dropped policies from 20261201_security_stage1.sql.

-- Members no longer write rounds or hole scores directly
drop policy if exists "Members insert pending rounds"        on public.rounds;
drop policy if exists "Members update pending rounds"        on public.rounds;
drop policy if exists "Members delete pending rounds"        on public.rounds;
drop policy if exists "Members insert holes on pending rounds" on public.round_holes;

-- Members no longer change submission status (the function does it)
drop policy if exists "Members update open submissions" on public.round_submissions;

-- Members only see their own submissions (restores independent verification)
drop policy if exists "Members read submissions" on public.round_submissions;
create policy "Members read own submissions" on public.round_submissions
    for select to authenticated
    using (submitted_by in (select p.player_id from public."Players" p
                            where p.auth_user_id = (select auth.uid()) and p."Active" = true));

-- Members may only add their own submissions, and only as 'Pending'
drop policy if exists "Members insert own submissions" on public.round_submissions;
create policy "Members insert own submissions" on public.round_submissions
    for insert to authenticated
    with check (status = 'Pending'
                and submitted_by in (select p.player_id from public."Players" p
                                     where p.auth_user_id = (select auth.uid()) and p."Active" = true));

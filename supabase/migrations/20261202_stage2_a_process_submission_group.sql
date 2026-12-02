-- IGA database security, Stage 2 (part A): server-side scorecard verification
--
-- Replaces the browser-side processSubmissionGroup() / saveCommissionerRound() /
-- approveIndividualRound() chain for AUTOMATIC approval with one database function.
--
-- Behaviour matches the old browser code:
--   * Looks for another PENDING submission group for the same event + round, submitted by a
--     DIFFERENT player, covering the same players with identical date / handicap / net score /
--     18 gross scores.
--   * On an exact match it creates the official rounds (+ 18 hole rows each), marks them
--     Approved ("Automatic Match"), and marks BOTH submission groups Approved.
--   * Otherwise it reports Pending (waiting, or "do not yet match").
--
-- Improvements over the browser version:
--   * All-or-nothing: any error rolls everything back (no half-created rounds to clean up).
--   * Callers must be the submitter of the group (or a commissioner).
--   * An advisory lock per event+round stops two simultaneous submissions from both approving.
--   * Re-running on an already-processed group is harmless.
--
-- This migration only ADDS a function. Nothing calls it until the updated site is deployed.

create or replace function public.process_submission_group(p_group_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
    v_uid              uuid := auth.uid();
    v_caller_player    bigint;
    v_is_commissioner  boolean := false;
    v_first            record;
    v_group_count      integer;
    v_nonpending       integer;
    v_status           text;
    v_other_group      uuid;
    v_found_other      boolean := false;
    v_sub              record;
    v_event            record;
    v_player           record;
    v_hole_count       integer;
    v_gross_total      integer;
    v_birdies          integer;
    v_eagles           integer;
    v_pars             integer;
    v_bogeys           integer;
    v_doubles          integer;
    v_triples          integer;
    v_hcp              integer;
    v_base             integer;
    v_rem              integer;
    v_round_id         integer;
    v_round_ids        bigint[] := '{}';
begin
    -- ------------------------------------------------------------------
    -- Who is calling?
    -- ------------------------------------------------------------------
    if v_uid is null then
        raise exception 'You must be signed in to submit a scorecard.' using errcode = '28000';
    end if;

    select p.player_id
      into v_caller_player
      from public."Players" p
     where p.auth_user_id = v_uid
       and p."Active" = true
     limit 1;

    v_is_commissioner := public.is_commissioner();

    if v_caller_player is null and not v_is_commissioner then
        raise exception 'Your login is not connected to an active IGA player.' using errcode = '42501';
    end if;

    -- ------------------------------------------------------------------
    -- Load the submission group
    -- ------------------------------------------------------------------
    select s.event_id, s.round_number, s.submitted_by
      into v_first
      from public.round_submissions s
     where s.submission_group_id = p_group_id
     order by s.player_id
     limit 1;

    if not found then
        raise exception 'Submission group could not be found.';
    end if;

    if not v_is_commissioner and v_first.submitted_by <> v_caller_player then
        raise exception 'You can only process your own submissions.' using errcode = '42501';
    end if;

    -- One verification at a time per event + round
    perform pg_advisory_xact_lock(
        hashtextextended('iga_submission:' || v_first.event_id::text || ':' || v_first.round_number::text, 0)
    );

    select count(*), count(*) filter (where s.status <> 'Pending'), min(s.status)
      into v_group_count, v_nonpending, v_status
      from public.round_submissions s
     where s.submission_group_id = p_group_id;

    if v_nonpending > 0 then
        return jsonb_build_object(
            'status',  v_status,
            'message', 'This submission has already been processed.',
            'roundIds', '[]'::jsonb
        );
    end if;

    -- ------------------------------------------------------------------
    -- Compare against each other pending group (independent submitter)
    -- ------------------------------------------------------------------
    for v_other_group in
        select s.submission_group_id
          from public.round_submissions s
         where s.event_id = v_first.event_id
           and s.round_number = v_first.round_number
           and s.status = 'Pending'
           and s.submitted_by <> v_first.submitted_by
           and s.submission_group_id is not null
           and s.submission_group_id <> p_group_id
         group by s.submission_group_id
         order by min(s.submitted_at)
    loop
        v_found_other := true;

        -- same number of players
        if (select count(*) from public.round_submissions o
             where o.submission_group_id = v_other_group) <> v_group_count then
            continue;
        end if;

        -- every player in this group must have an identical card in the other group
        if exists (
            select 1
              from public.round_submissions a
             where a.submission_group_id = p_group_id
               and not exists (
                   select 1
                     from public.round_submissions b
                    where b.submission_group_id = v_other_group
                      and b.player_id = a.player_id
                      and b.round_date is not distinct from a.round_date
                      and b.handicap_used is not distinct from a.handicap_used
                      and b.net_score is not distinct from a.net_score
                      and (case when jsonb_typeof(a.gross_scores) = 'array'
                                then jsonb_array_length(a.gross_scores) else -1 end) = 18
                      and (case when jsonb_typeof(b.gross_scores) = 'array'
                                then jsonb_array_length(b.gross_scores) else -1 end) = 18
                      and a.gross_scores = b.gross_scores
               )
        ) then
            continue;
        end if;

        -- --------------------------------------------------------------
        -- MATCH FOUND: create the official, approved rounds
        -- --------------------------------------------------------------
        v_round_ids := '{}';

        for v_sub in
            select *
              from public.round_submissions
             where submission_group_id = p_group_id
             order by player_id
        loop
            -- validate the card
            if v_sub.handicap_used is null then
                raise exception 'Handicap used is required.';
            end if;
            if v_sub.net_score is null then
                raise exception 'A valid 18Birdies net score is required.';
            end if;
            if jsonb_typeof(v_sub.gross_scores) is distinct from 'array'
               or jsonb_array_length(v_sub.gross_scores) <> 18 then
                raise exception 'Exactly 18 hole scores are required.';
            end if;
            if exists (
                select 1
                  from jsonb_array_elements(v_sub.gross_scores) e
                 where (case when jsonb_typeof(e.value) = 'number'
                             then ((e.value #>> '{}')::numeric between 1 and 20
                                   and (e.value #>> '{}')::numeric = trunc((e.value #>> '{}')::numeric))
                             else false end) = false
            ) then
                raise exception 'Each hole score must be a whole number between 1 and 20.';
            end if;

            -- event must be open
            select ev.id, ev.event_name, ev.event_date, ev.season_id, ev.course_id, ev.status
              into v_event
              from public.events_table ev
             where ev.id = v_sub.event_id;
            if not found then
                raise exception 'Event could not be found.';
            end if;
            if v_event.status is distinct from 'Open' then
                raise exception 'This event is not open for score entry.';
            end if;

            -- player must exist and be active
            select pl."Name" as player_name, pl."Active" as player_active
              into v_player
              from public."Players" pl
             where pl.player_id = v_sub.player_id;
            if not found then
                raise exception 'Player could not be found.';
            end if;
            if not coalesce(v_player.player_active, false) then
                raise exception 'This player is not active.';
            end if;

            -- course must have 18 holes
            select count(*) into v_hole_count
              from public.course_holes ch
             where ch.course_id = v_event.course_id;
            if v_hole_count <> 18 then
                raise exception 'This course must have 18 holes configured. Found %.', v_hole_count;
            end if;

            -- one round per player per event
            if exists (
                select 1 from public.rounds r
                 where r.event_id = v_sub.event_id
                   and r.player_id = v_sub.player_id
            ) then
                raise exception '% already has a round entered for this event.', v_player.player_name;
            end if;

            -- scoring breakdown from the course pars
            select sum(t.g)::integer,
                   (count(*) filter (where t.g - t.par <= -2))::integer,
                   (count(*) filter (where t.g - t.par = -1))::integer,
                   (count(*) filter (where t.g - t.par = 0))::integer,
                   (count(*) filter (where t.g - t.par = 1))::integer,
                   (count(*) filter (where t.g - t.par = 2))::integer,
                   (count(*) filter (where t.g - t.par >= 3))::integer
              into v_gross_total, v_eagles, v_birdies, v_pars, v_bogeys, v_doubles, v_triples
              from (
                   select (v_sub.gross_scores ->> (ch.hole_number - 1))::numeric::integer as g,
                          ch.par
                     from public.course_holes ch
                    where ch.course_id = v_event.course_id
              ) t;

            -- Official round. Final values match what approveIndividualRound() produced in the
            -- browser: Approved / "Automatic Match", counts_for_qualification = true,
            -- points_earned = 0, finish_position = null.
            insert into public.rounds (
                player_id, course_id, round_date, gross_score, net_score, handicap_used,
                points_earned, birdies, eagles, pars, bogeys, double_bogeys, triple_bogeys,
                fairways_hit, greens_hit, putts, "Notes", season_id, event_id,
                approval_status, approved_by, approved_date,
                counts_for_qualification, finish_position
            ) values (
                v_sub.player_id, v_event.course_id, coalesce(v_sub.round_date, v_event.event_date),
                v_gross_total, v_sub.net_score, v_sub.handicap_used,
                0, v_birdies, v_eagles, v_pars, v_bogeys, v_doubles, v_triples,
                null, null, null, nullif(v_sub.notes, ''), v_event.season_id, v_sub.event_id,
                'Approved', 'Automatic Match', (now() at time zone 'utc'),
                true, null
            )
            returning id into v_round_id;

            -- 18 hole rows (round_holes.net_score is generated by the database)
            v_hcp  := greatest(0, floor(v_sub.handicap_used))::integer;
            v_base := v_hcp / 18;
            v_rem  := v_hcp % 18;

            insert into public.round_holes (round_id, hole_number, gross_score, handicap_strokes)
            select v_round_id,
                   ch.hole_number,
                   (v_sub.gross_scores ->> (ch.hole_number - 1))::numeric::integer,
                   case when ch.handicap_index is null or ch.handicap_index < 1 or ch.handicap_index > 18
                        then 0
                        else v_base + (case when ch.handicap_index <= v_rem then 1 else 0 end)
                   end
              from public.course_holes ch
             where ch.course_id = v_event.course_id
             order by ch.hole_number;

            v_round_ids := array_append(v_round_ids, v_round_id::bigint);
        end loop;

        -- both submission groups are now verified
        update public.round_submissions
           set status = 'Approved',
               notes  = 'Automatically approved after matching independent submission.'
         where submission_group_id in (p_group_id, v_other_group);

        return jsonb_build_object(
            'status',   'Approved',
            'message',  'Matching independent submissions were automatically approved.',
            'roundIds', to_jsonb(v_round_ids)
        );
    end loop;

    -- ------------------------------------------------------------------
    -- No match
    -- ------------------------------------------------------------------
    if v_found_other then
        return jsonb_build_object(
            'status',  'Pending',
            'message', 'An independent submission exists, but the scorecards do not yet match.'
        );
    end if;

    return jsonb_build_object(
        'status',  'Pending',
        'message', 'Waiting for an independent player submission.'
    );
end;
$$;

-- Only signed-in users may call it (the function itself checks who they are).
revoke all on function public.process_submission_group(uuid) from public, anon;
grant execute on function public.process_submission_group(uuid) to authenticated;

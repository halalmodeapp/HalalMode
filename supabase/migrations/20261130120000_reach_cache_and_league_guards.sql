-- 1. Restore rounds.thin caching in league_thin_note() so short-set members
--    do not trigger a full-pool counterfactual scan on every round fetch.
-- 2. Require current legal consent in public.get_my_reach().
-- 3. Align accepts_row empty-string occupation handling with src/matching/league.ts.

create or replace function halal_mode_private.league_thin_note(p_round uuid, p_user uuid, p_count int)
returns jsonb
language plpgsql
security definer
set search_path = public, halal_mode_private
as $$
declare
  r rounds%rowtype;
  candidate record;
  note jsonb;
begin
  select * into r from rounds where id = p_round and user_id = p_user;
  if r.cycle_date is null or p_count >= (select introductions from tier_limits(r.tier)) then return null; end if;
  if r.thin is not null then
    return nullif(r.thin, '{}'::jsonb);
  end if;
  if exists (select 1 from league_seats s join league_jobs j using(cycle_date, wave, stratum, table_no)
    where s.user_id = p_user and s.cycle_date = r.cycle_date and j.status = 'failed') then
    return jsonb_build_object('incomplete', true);
  end if;
  if not exists (select 1 from league_cycles where cycle_date = r.cycle_date and phase = 'sealed') then
    return null;
  end if;
  select * into candidate from member_reach(p_user);
  if candidate.reach <= p_count and candidate.gain > 0 and candidate.criterion is not null then
    note := jsonb_build_object('criterion', candidate.criterion);
  end if;
  update rounds set thin = coalesce(note, '{}'::jsonb) where id = p_round;
  return note;
end;
$$;

create or replace function public.get_my_reach()
returns jsonb
language plpgsql
stable
security definer
set search_path = public, halal_mode_private
as $$
declare
  v_me uuid := auth.uid();
  r record;
begin
  if v_me is null then raise exception 'Authentication required' using errcode = '42501'; end if;
  if not halal_mode_private.member_has_current_legal_consents(v_me) then
    raise exception 'Legal consent required' using errcode = '42501';
  end if;
  select * into r from member_reach(v_me);
  return jsonb_build_object('reach', r.reach, 'wanted', r.wanted, 'criterion', r.criterion, 'gain', r.gain);
end;
$$;

do $$
declare
  definition text := pg_get_functiondef('halal_mode_private.accepts_row(halal_mode_private.member_matching_facts,halal_mode_private.member_matching_facts,text)'::regprocedure);
  previous text := $prev$or b.occupation is null or b.occupation = 'prefer_not_to_say' or b.occupation = any(a.preferred_occupations)$prev$;
  replacement text := $next$or nullif(b.occupation, '') is null or b.occupation = 'prefer_not_to_say' or b.occupation = any(a.preferred_occupations)$next$;
begin
  if strpos(definition, previous) = 0 then
    raise exception 'Expected accepts_row occupation condition';
  end if;
  execute replace(definition, previous, replacement);
end;
$$;

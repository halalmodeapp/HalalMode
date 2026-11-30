-- 1. Restore rounds.thin caching in league_thin_note() so short-set members
--    do not trigger a full-pool counterfactual scan on every round fetch.
-- 2. Require current legal consent in public.get_my_reach().
-- 3. Align accepts_row empty-string occupation handling with src/matching/league.ts.

-- Cached short-set notes are valid only while matching inputs are unchanged.
create table halal_mode_private.member_reach_cache_epoch (
  singleton boolean primary key default true check (singleton),
  epoch bigint not null default 0
);
insert into halal_mode_private.member_reach_cache_epoch (singleton, epoch) values (true, 0);
revoke all on table halal_mode_private.member_reach_cache_epoch from public, anon, authenticated;

create function halal_mode_private.bump_member_reach_cache_epoch()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, halal_mode_private
as $$
begin
  update halal_mode_private.member_reach_cache_epoch set epoch = epoch + 1 where singleton;
  return null;
end;
$$;
revoke all on function halal_mode_private.bump_member_reach_cache_epoch() from public, anon, authenticated;

create trigger profiles_reach_cache_epoch after insert or update or delete on public.profiles
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger preferences_reach_cache_epoch after insert or update or delete on public.private_preferences
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger entitlements_reach_cache_epoch after insert or update or delete on halal_mode_private.member_entitlements
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger activity_reach_cache_epoch after insert or update or delete on halal_mode_private.league_member_activity
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger league_config_reach_cache_epoch after insert or update or delete on halal_mode_private.league_config
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger connections_reach_cache_epoch after insert or update or delete on public.connections
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger blocks_reach_cache_epoch after insert or update or delete on public.blocks
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger mutual_queue_reach_cache_epoch after insert or update or delete on public.mutual_connection_queue
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger pair_exposure_reach_cache_epoch after insert or update or delete on halal_mode_private.pair_exposure
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger member_hides_reach_cache_epoch after insert or update or delete on halal_mode_private.member_hides
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger returns_reach_cache_epoch after insert or update or delete on halal_mode_private.league_returns
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger legal_history_reach_cache_epoch after insert or update or delete on halal_mode_private.member_legal_consent_history
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();
create trigger legal_registry_reach_cache_epoch after insert or update or delete on halal_mode_private.legal_document_registry
  for each statement execute function halal_mode_private.bump_member_reach_cache_epoch();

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
  cache_epoch bigint;
begin
  select * into r from rounds where id = p_round and user_id = p_user;
  if r.cycle_date is null or p_count >= (select introductions from tier_limits(r.tier)) then return null; end if;
  if exists (select 1 from league_seats s join league_jobs j using(cycle_date, wave, stratum, table_no)
    where s.user_id = p_user and s.cycle_date = r.cycle_date and j.status = 'failed') then
    return jsonb_build_object('incomplete', true);
  end if;
  if not exists (select 1 from league_cycles where cycle_date = r.cycle_date and phase = 'sealed') then
    return null;
  end if;
  select epoch into cache_epoch from halal_mode_private.member_reach_cache_epoch where singleton;
  if r.thin->>'epoch' = cache_epoch::text then
    if (r.thin->>'reach')::int <= p_count
      and (r.thin->>'gain')::int > 0
      and nullif(r.thin->>'criterion', '') is not null then
      return jsonb_build_object('criterion', r.thin->>'criterion');
    end if;
    return null;
  end if;
  select * into candidate from member_reach(p_user);
  if candidate.reach <= p_count and candidate.gain > 0 and candidate.criterion is not null then
    note := jsonb_build_object('criterion', candidate.criterion);
  end if;
  update rounds set thin = jsonb_build_object(
    'epoch', cache_epoch,
    'reach', candidate.reach,
    'wanted', candidate.wanted,
    'criterion', candidate.criterion,
    'gain', candidate.gain
  ) where id = p_round;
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

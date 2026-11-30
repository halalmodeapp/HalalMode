-- League rounds have a separate slot per cycle. A future league round does
-- not use the open uncycled slot that the demo needs.
do $$
declare
  definition text := pg_get_functiondef('public.request_demo_round()'::regprocedure);
  previous text := '  if exists (select 1 from public.rounds where user_id = v_me and submitted_at is null) then';
  replacement text := $check$  if exists (
    select 1 from public.rounds r
    where r.user_id = v_me and r.submitted_at is null
      and (r.cycle_date is null or (r.opens_at <= now() and r.expires_at > now()))
  ) then$check$;
begin
  if strpos(definition, previous) = 0 then
    raise exception 'Expected request_demo_round availability check';
  end if;
  execute replace(definition, previous, replacement);
end;
$$;

-- A completed pair of Lab/Quiz answers is a reveal, not a turn owed.
alter table halal_mode_private.halal_cards_sessions
  drop constraint halal_cards_sessions_awaiting_check,
  add constraint halal_cards_sessions_awaiting_check
  check (awaiting in ('host', 'guest', 'both', 'reveal'));

create or replace function public.submit_halal_cards_answer(p_session_id uuid, p_key text, p_answer jsonb, p_awaiting text default null)
returns jsonb
language plpgsql
security definer
set search_path = public, halal_mode_private as $$
declare
  v_session halal_mode_private.halal_cards_sessions;
begin
  perform halal_mode_private.require_current_legal_consents(auth.uid());
  v_session := halal_mode_private.halal_cards_session_for_update(p_session_id);
  if v_session.status <> 'active' then
    raise exception 'This session is not in play' using errcode = '55000';
  end if;
  insert into halal_mode_private.halal_cards_answers (session_id, answer_key, user_id, answer)
  values (p_session_id, p_key, auth.uid(), p_answer)
  on conflict (session_id, answer_key, user_id) do nothing;
  -- An immutable retry must not rewrite attention for a later step.
  if not found then
    return halal_mode_private.halal_cards_session_json(v_session);
  end if;
  update halal_mode_private.halal_cards_sessions
     set updated_at = now(), version = version + 1,
         awaiting = case when exists (
           select 1 from halal_mode_private.halal_cards_answers a
           where a.session_id = p_session_id and a.answer_key = p_key and a.user_id <> auth.uid()
         ) then case when v_session.state->>'kind' in ('lab', 'quiz') then 'reveal' end
          when v_session.host_id = auth.uid() then 'guest' else 'host' end
   where id = p_session_id
  returning * into v_session;
  return halal_mode_private.halal_cards_session_json(v_session);
end;
$$;

create or replace function public.get_halal_cards_attention()
returns jsonb
language plpgsql
stable
security definer
set search_path = public, halal_mode_private
as $$
begin
  perform halal_mode_private.require_current_legal_consents(auth.uid());
  return coalesce((
    select jsonb_object_agg(x.connection_id, x.waiting)
    from (
      select c.id as connection_id,
        (select count(*) from halal_mode_private.halal_cards_sessions s
          where s.connection_id = c.id
            and ((s.status = 'invited' and s.host_id <> auth.uid() and s.created_at > now() - interval '7 days')
              or (s.status = 'active' and (
                    s.awaiting in ('both', 'reveal')
                 or (s.awaiting = 'host' and s.host_id = auth.uid())
                 or (s.awaiting = 'guest' and s.host_id <> auth.uid())))))
        + (select count(*) from halal_mode_private.halal_cards_guide g
            where g.connection_id = c.id and g.removed_at is null
              and g.agreed_at is null and g.proposed_by <> auth.uid()) as waiting
      from public.connections c
      where auth.uid() in (c.user_a, c.user_b) and c.closed_at is null and c.stage = 'open'
    ) x
    where x.waiting > 0
  ), '{}'::jsonb);
end;
$$;

create or replace function halal_mode_private.notify_halal_cards_session()
returns trigger
language plpgsql
security definer
set search_path = public, halal_mode_private as $$
declare
  v_guest uuid := halal_mode_private.halal_cards_guest_of(new);
  v_actor uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    perform halal_mode_private.enqueue_notification(v_guest, 'halal_cards');
    return new;
  end if;
  if old.status = 'invited' and new.status = 'active' then
    perform halal_mode_private.enqueue_notification(new.host_id, 'halal_cards');
    return new;
  end if;
  if new.status = 'active' and new.awaiting is distinct from old.awaiting and new.awaiting is not null then
    if new.awaiting = 'reveal' then
      perform halal_mode_private.enqueue_notification(
        case when v_actor = new.host_id then v_guest else new.host_id end,
        'halal_cards', '{}'::jsonb, interval '1 minute'
      );
      return new;
    end if;
    if new.awaiting in ('host', 'both') and new.host_id is distinct from v_actor then
      perform halal_mode_private.enqueue_notification(new.host_id, 'halal_cards', '{}'::jsonb, interval '1 minute');
    end if;
    if new.awaiting in ('guest', 'both') and v_guest is distinct from v_actor then
      perform halal_mode_private.enqueue_notification(v_guest, 'halal_cards', '{}'::jsonb, interval '1 minute');
    end if;
  end if;
  return new;
end;
$$;

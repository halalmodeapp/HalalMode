-- Track permanent or repeated blur failures so undecodable formats (e.g. WebP/HEIC)
-- or corrupt objects cannot starve the 10-item blurred-photo queue indefinitely.
create table if not exists halal_mode_private.photo_blur_failures (
  path text primary key,
  user_id uuid not null,
  attempts integer not null default 1,
  failed_at timestamptz not null default now()
);

alter table halal_mode_private.photo_blur_failures enable row level security;
revoke all on halal_mode_private.photo_blur_failures from public, anon, authenticated;

create or replace function public.photos_to_blur_service(p_limit integer default 10)
returns jsonb
language sql
stable
security definer
set search_path = public, halal_mode_private
as $function$
  select coalesce(jsonb_agg(jsonb_build_object('user_id', due.id, 'path', due.path)), '[]'::jsonb)
  from (
    select p.id, ph.path
    from public.profiles p, unnest(coalesce(p.photos, '{}'::text[])) with ordinality as ph(path, n)
    where p.onboarding_complete and ph.n <= 3
      and not exists (select 1 from halal_mode_private.photo_blurs b where b.path = ph.path)
      and not exists (
        select 1 from halal_mode_private.photo_blur_failures f
        where f.path = ph.path
          and (f.attempts >= 3 or f.failed_at > now() - interval '6 hours')
      )
    order by p.updated_at desc, ph.n asc
    limit greatest(1, least(p_limit, 50))
  ) due;
$function$;

create or replace function public.mark_photo_blurred_service(p_user_id uuid, p_path text)
returns void
language plpgsql
security definer
set search_path = public, halal_mode_private
as $function$
begin
  insert into halal_mode_private.photo_blurs (path, user_id)
  values (p_path, p_user_id)
  on conflict (path) do nothing;

  delete from halal_mode_private.photo_blur_failures where path = p_path;
end;
$function$;

create or replace function public.mark_photo_blur_failed_service(
  p_user_id uuid,
  p_path text,
  p_permanent boolean default false
)
returns void
language sql
security definer
set search_path = public, halal_mode_private
as $function$
  insert into halal_mode_private.photo_blur_failures (path, user_id, attempts, failed_at)
  values (p_path, p_user_id, case when p_permanent then 3 else 1 end, now())
  on conflict (path) do update
    set attempts = case when p_permanent then 3 else halal_mode_private.photo_blur_failures.attempts + 1 end,
        failed_at = now();
$function$;

revoke all on function public.mark_photo_blur_failed_service(uuid, text, boolean) from public, anon, authenticated;
grant execute on function public.mark_photo_blur_failed_service(uuid, text, boolean) to service_role;

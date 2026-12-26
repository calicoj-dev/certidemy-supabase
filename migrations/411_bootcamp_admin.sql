-- 411: the console page for boot camp classes, codes and students. Functions only; no table changes.
--
-- Every function answers a platform admin and nobody else. The tables stay closed (410).
-- Caller: certidemy-web, /console/bootcamps.

-- One class with its students, or every class without them (newest first).
create function public.admin_bootcamp_classes(p_class uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', c.id, 'slug', c.bootcamp_slug, 'starts_at', c.starts_at, 'city', c.city, 'venue', c.venue, 'seats', c.seats,
      'taken', (select count(*)::int from bootcamp_seats s where s.class_id = c.id),
      'codes', (select coalesce(jsonb_agg(jsonb_build_object(
          'id', k.id, 'code', k.code, 'kind', k.kind, 'max_uses', k.max_uses, 'referrer', k.referrer,
          'expires_at', k.expires_at,
          'used', (select count(*)::int from bootcamp_seats s where s.code_id = k.id)
        ) order by k.created_at, k.code), '[]'::jsonb) from bootcamp_codes k where k.class_id = c.id),
      'students', case when p_class is null then null else (
        select coalesce(jsonb_agg(jsonb_build_object(
          'id', s.id, 'name', p.full_name, 'email', u.email, 'joined_at', s.created_at, 'project_url', s.project_url,
          'code', (select k.code from bootcamp_codes k where k.id = s.code_id),
          'steps', (select coalesce(jsonb_agg(g.step_id), '[]'::jsonb) from bootcamp_progress g where g.seat_id = s.id)
        ) order by s.created_at, s.id), '[]'::jsonb)
        from bootcamp_seats s join auth.users u on u.id = s.user_id left join profiles p on p.id = s.user_id
        where s.class_id = c.id) end
    ) order by c.starts_at desc, c.id), '[]'::jsonb)
    from bootcamp_classes c where p_class is null or c.id = p_class);
end $$;

-- p_id null creates. The boot camp of an existing class never changes: its students' progress belongs to it.
create function public.admin_save_bootcamp_class(
  p_id uuid, p_slug text, p_starts_at timestamptz, p_city text, p_venue text, p_seats int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  if p_id is null then
    insert into bootcamp_classes (bootcamp_slug, starts_at, city, venue, seats)
    values (p_slug, p_starts_at, btrim(p_city), nullif(btrim(p_venue), ''), p_seats) returning id into v_id;
    return jsonb_build_object('status', 'ok', 'id', v_id);
  end if;
  perform 1 from bootcamp_classes where id = p_id for update;
  if not found then return jsonb_build_object('status', 'not_found'); end if;
  if (select count(*) from bootcamp_seats where class_id = p_id) > p_seats then
    return jsonb_build_object('status', 'seats_taken');
  end if;
  update bootcamp_classes set starts_at = p_starts_at, city = btrim(p_city), venue = nullif(btrim(p_venue), ''),
         seats = p_seats where id = p_id;
  return jsonb_build_object('status', 'ok', 'id', p_id);
end $$;

-- Only an empty class goes; its codes go with it.
create function public.admin_delete_bootcamp_class(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  perform 1 from bootcamp_classes where id = p_id for update;
  if exists (select 1 from bootcamp_seats where class_id = p_id) then
    return jsonb_build_object('status', 'has_students');
  end if;
  delete from bootcamp_classes where id = p_id;
  return jsonb_build_object('status', case when found then 'ok' else 'not_found' end);
end $$;

-- All the codes or none: one that exists already refuses the whole batch.
create function public.admin_add_bootcamp_codes(
  p_class uuid, p_codes text[], p_kind text, p_max_uses int, p_referrer text, p_expires_at timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  if coalesce(cardinality(p_codes), 0) not between 1 and 200 then return jsonb_build_object('status', 'invalid'); end if;
  if not exists (select 1 from bootcamp_classes where id = p_class) then
    return jsonb_build_object('status', 'not_found');
  end if;
  insert into bootcamp_codes (class_id, code, kind, max_uses, referrer, expires_at)
  select p_class, x, p_kind, p_max_uses, nullif(btrim(p_referrer), ''), p_expires_at from unnest(p_codes) x;
  return jsonb_build_object('status', 'ok');
exception when unique_violation then return jsonb_build_object('status', 'taken');
end $$;

-- Closing a code is an expiry of now. People already inside keep their seat.
create function public.admin_set_bootcamp_code(p_id uuid, p_max_uses int, p_expires_at timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  update bootcamp_codes set max_uses = p_max_uses, expires_at = p_expires_at where id = p_id;
  return jsonb_build_object('status', case when found then 'ok' else 'not_found' end);
end $$;

-- Access without a code, for someone who already has an account.
create function public.admin_add_bootcamp_student(p_class uuid, p_email text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_user uuid; v_seats int;
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  select seats into v_seats from bootcamp_classes where id = p_class for update;
  if v_seats is null then return jsonb_build_object('status', 'not_found'); end if;
  select id into v_user from auth.users where lower(email) = lower(btrim(p_email)) order by created_at limit 1;
  if v_user is null then return jsonb_build_object('status', 'no_account'); end if;
  if exists (select 1 from bootcamp_seats where class_id = p_class and user_id = v_user) then
    return jsonb_build_object('status', 'already');
  end if;
  if (select count(*) from bootcamp_seats where class_id = p_class) >= v_seats then
    return jsonb_build_object('status', 'full');
  end if;
  insert into bootcamp_seats (class_id, user_id) values (p_class, v_user);
  return jsonb_build_object('status', 'ok');
end $$;

-- Frees the seat and deletes that person's progress in this class.
create function public.admin_remove_bootcamp_student(p_seat uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not is_platform_admin() then raise exception 'not permitted' using errcode = '42501'; end if;
  delete from bootcamp_seats where id = p_seat;
  return jsonb_build_object('status', case when found then 'ok' else 'not_found' end);
end $$;

-- Post-conditions: visitors cannot call these, signed-in people can, and with no admin behind it every one refuses.
do $$
declare v_bad text; v_said text;
begin
  execute (select string_agg(format('revoke all on function %s from public, anon, authenticated; grant execute on function %s to authenticated;',
             oid::regprocedure, oid::regprocedure), ' ')
             from pg_proc where pronamespace = 'public'::regnamespace and proname like 'admin\_%bootcamp%');
  select string_agg(oid::regprocedure::text, ', ') into v_bad from pg_proc
   where pronamespace = 'public'::regnamespace and proname like 'admin\_%bootcamp%'
     and (has_function_privilege('anon', oid, 'execute') or not has_function_privilege('authenticated', oid, 'execute')
          or prosrc not like '%if not is_platform_admin() then raise exception%');
  if v_bad is not null then raise exception '411: wrong function access: %', v_bad; end if;
  begin
    perform public.admin_bootcamp_classes();
    v_said := 'answered';
  exception when insufficient_privilege then v_said := 'refused';
  end;
  if v_said <> 'refused' then raise exception '411: answered without an admin'; end if;
end $$;

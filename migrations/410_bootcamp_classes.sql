-- 410: Boot camps: classes, access codes, seats and step progress. A new product beside certifications; it touches
-- no existing table. The guide's text lives in certidemy-web (lib/bootcamps), keyed by bootcamp_slug and step id.
--
-- Everything is closed to PostgREST: a signed-in person reaches only their own seat, through the four functions.
-- Writers: the functions below; a platform admin in the SQL editor for classes and codes (no console page yet).
-- Readers: certidemy-web, lib/bootcamps/data.ts, through my_bootcamps().

create table public.bootcamp_classes (
  id            uuid primary key default gen_random_uuid(),
  bootcamp_slug text not null check (bootcamp_slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  starts_at     timestamptz not null,
  city          text not null check (char_length(city) between 1 and 80),
  venue         text check (char_length(venue) between 1 and 160),
  seats         int not null check (seats between 1 and 500),
  created_at    timestamptz not null default now()
);

-- kind: 'class' is shared by the room, 'personal' works once, 'referral' also records who sent them.
create table public.bootcamp_codes (
  id         uuid primary key default gen_random_uuid(),
  class_id   uuid not null references public.bootcamp_classes(id) on delete cascade,
  code       text not null unique check (code ~ '^[A-Z0-9]{8,24}$'),
  kind       text not null default 'class' check (kind in ('class', 'personal', 'referral')),
  max_uses   int not null check (max_uses between 1 and 500),
  referrer   text check (char_length(referrer) between 1 and 120),
  expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  constraint bootcamp_codes_personal_once check (kind <> 'personal' or max_uses = 1),
  constraint bootcamp_codes_referrer check ((kind = 'referral') = (referrer is not null))
);
create index bootcamp_codes_class on public.bootcamp_codes (class_id);

create table public.bootcamp_seats (
  id          uuid primary key default gen_random_uuid(),
  class_id    uuid not null references public.bootcamp_classes(id) on delete restrict,
  user_id     uuid not null references auth.users(id) on delete cascade,
  code_id     uuid references public.bootcamp_codes(id) on delete set null,
  project_url text check (project_url ~ '^https://[^[:space:]]+$' and char_length(project_url) <= 300),
  created_at  timestamptz not null default now(),
  unique (class_id, user_id)
);
create index bootcamp_seats_user on public.bootcamp_seats (user_id);
create index bootcamp_seats_code on public.bootcamp_seats (code_id);

create table public.bootcamp_progress (
  seat_id uuid not null references public.bootcamp_seats(id) on delete cascade,
  step_id text not null check (step_id ~ '^[0-9]{1,2}[a-z]?$'),
  done_at timestamptz not null default now(),
  primary key (seat_id, step_id)
);

-- Wrong codes only, so guessing one is slow.
create table public.bootcamp_code_misses (
  user_id uuid not null references auth.users(id) on delete cascade,
  at      timestamptz not null default now()
);
create index bootcamp_code_misses_user on public.bootcamp_code_misses (user_id, at);

alter table public.bootcamp_classes enable row level security;
alter table public.bootcamp_codes enable row level security;
alter table public.bootcamp_seats enable row level security;
alter table public.bootcamp_progress enable row level security;
alter table public.bootcamp_code_misses enable row level security;
revoke all on public.bootcamp_classes, public.bootcamp_codes, public.bootcamp_seats, public.bootcamp_progress,
              public.bootcamp_code_misses from public, anon, authenticated;

-- Spaces, hyphens and case do not matter when typing a code. Locking the class row keeps two people from taking
-- the last seat. Someone who already holds a seat gets 'ok' again, even after the code expires.
create function public.redeem_bootcamp_code(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_user uuid := auth.uid();
  v_code bootcamp_codes%rowtype;
  v_class bootcamp_classes%rowtype;
begin
  if v_user is null then return jsonb_build_object('status', 'signed_out'); end if;
  if (select count(*) from bootcamp_code_misses where user_id = v_user and at > now() - interval '10 minutes') >= 10 then
    return jsonb_build_object('status', 'too_many');
  end if;
  select * into v_code from bootcamp_codes
   where code = upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  if v_code.id is null then
    insert into bootcamp_code_misses (user_id) values (v_user);
    return jsonb_build_object('status', 'not_found');
  end if;
  select * into v_class from bootcamp_classes where id = v_code.class_id for update;
  if not exists (select 1 from bootcamp_seats where class_id = v_class.id and user_id = v_user) then
    if v_code.expires_at <= now() then return jsonb_build_object('status', 'expired'); end if;
    if (select count(*) from bootcamp_seats where code_id = v_code.id) >= v_code.max_uses
       or (select count(*) from bootcamp_seats where class_id = v_class.id) >= v_class.seats then
      return jsonb_build_object('status', 'full');
    end if;
    insert into bootcamp_seats (class_id, user_id, code_id) values (v_class.id, v_user, v_code.id);
  end if;
  return jsonb_build_object('status', 'ok', 'slug', v_class.bootcamp_slug);
end $$;

-- The caller's seats, newest class first.
create function public.my_bootcamps()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'slug', c.bootcamp_slug, 'starts_at', c.starts_at, 'city', c.city, 'venue', c.venue,
           'project_url', s.project_url,
           'steps', (select coalesce(jsonb_agg(p.step_id), '[]'::jsonb) from bootcamp_progress p where p.seat_id = s.id)
         ) order by c.starts_at desc, s.id), '[]'::jsonb)
    from bootcamp_seats s join bootcamp_classes c on c.id = s.class_id
   where s.user_id = auth.uid();
$$;

-- The seat a boot camp page writes to: the same "newest class" my_bootcamps() lists first.
create function public.bootcamp_my_seat(p_slug text)
returns uuid language sql stable security definer set search_path = public as $$
  select s.id from bootcamp_seats s join bootcamp_classes c on c.id = s.class_id
   where s.user_id = auth.uid() and c.bootcamp_slug = p_slug
   order by c.starts_at desc, s.id limit 1;
$$;

create function public.set_bootcamp_step(p_slug text, p_step text, p_done boolean)
returns boolean language plpgsql security definer set search_path = public as $$
declare v_seat uuid := bootcamp_my_seat(p_slug);
begin
  if v_seat is null then return false; end if;
  if p_done then
    insert into bootcamp_progress (seat_id, step_id) values (v_seat, p_step) on conflict do nothing;
  else
    delete from bootcamp_progress where seat_id = v_seat and step_id = p_step;
  end if;
  return true;
end $$;

create function public.set_bootcamp_project_url(p_slug text, p_url text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update bootcamp_seats set project_url = nullif(btrim(p_url), '') where id = bootcamp_my_seat(p_slug);
  return found;
end $$;

revoke all on function public.redeem_bootcamp_code(text), public.my_bootcamps(), public.bootcamp_my_seat(text),
  public.set_bootcamp_step(text, text, boolean), public.set_bootcamp_project_url(text, text)
  from public, anon, authenticated;
grant execute on function public.redeem_bootcamp_code(text), public.my_bootcamps(),
  public.set_bootcamp_step(text, text, boolean), public.set_bootcamp_project_url(text, text) to authenticated;

-- Post-conditions: no direct table access; signed-in people reach the four functions, visitors none; no caller, no data.
do $$
declare v_bad text;
begin
  select string_agg(r || ' ' || p || ' ' || t, ', ') into v_bad
    from unnest(array['anon', 'authenticated']) r, unnest(array['select', 'insert', 'update', 'delete']) p,
         unnest(array['bootcamp_classes', 'bootcamp_codes', 'bootcamp_seats', 'bootcamp_progress', 'bootcamp_code_misses']) t
   where has_table_privilege(r, ('public.' || t)::regclass, p);
  if v_bad is not null then raise exception '410: direct table access: %', v_bad; end if;
  select string_agg(oid::regprocedure::text, ', ') into v_bad from pg_proc
   where pronamespace = 'public'::regnamespace and proname like '%bootcamp%'
     and (has_function_privilege('anon', oid, 'execute')
          or has_function_privilege('authenticated', oid, 'execute') = (proname = 'bootcamp_my_seat'));
  if v_bad is not null then raise exception '410: wrong function access: %', v_bad; end if;
  if public.my_bootcamps() <> '[]'::jsonb or public.redeem_bootcamp_code('X') ->> 'status' <> 'signed_out' then
    raise exception '410: answered without a caller';
  end if;
end $$;

-- =====================================================================
-- plus80: „Laptop und Handy sind eins“ – Skyline am Laptop mit dem Handy verbinden
--  • status: Skyline meldet den ZUSTAND des Laptops (läuft, Speicher, Akku, Fehler)
--            – NICHT, was jemand am Laptop tut; keine Bildschirminhalte, keine Tastatur.
--  • befehle: der Besitzer schickt vom Handy Aufgaben (aufräumen, herunterfahren …),
--            Skyline holt sie ab und bestätigt. Nur der eigene Account, RLS-geschützt.
-- =====================================================================

-- Zustand des Laptops (ein Eintrag je Gerät)
create table if not exists public.pc_status (
  device_id  uuid primary key references public.web_devices on delete cascade,
  user_id    uuid not null references auth.users on delete cascade,
  online     boolean not null default true,
  data       jsonb   not null default '{}'::jsonb,   -- {disk,ram,cpu,battery,av,updates,junk,summary}
  updated_at timestamptz not null default now()
);
alter table public.pc_status enable row level security;
drop policy if exists "eigenen Laptop-Zustand sehen" on public.pc_status;
create policy "eigenen Laptop-Zustand sehen" on public.pc_status for select using (user_id = auth.uid());

-- Aufgaben vom Handy an den Laptop
create table if not exists public.pc_jobs (
  id         bigint generated always as identity primary key,
  device_id  uuid not null references public.web_devices on delete cascade,
  user_id    uuid not null references auth.users on delete cascade,
  cmd        text not null,                 -- check | cleanup | sort_downloads | shutdown | standby | say | open
  arg        text,
  status     text not null default 'neu',   -- neu | fertig | fehler
  result     text,
  created_at timestamptz not null default now(),
  done_at    timestamptz
);
create index if not exists pc_jobs_offen on public.pc_jobs (device_id) where status = 'neu';
alter table public.pc_jobs enable row level security;
drop policy if exists "eigene Laptop-Aufgaben" on public.pc_jobs;
create policy "eigene Laptop-Aufgaben" on public.pc_jobs for select using (user_id = auth.uid());

-- Erlaubte Befehle (alles Weitere lehnt der Server ab)
create or replace function public._pc_cmd_ok(p text) returns boolean language sql immutable as $$
  select p in ('check','cleanup','sort_downloads','shutdown','standby','say','open');
$$;

-- LAPTOP (Skyline): eigenen Zustand melden
create or replace function public.pc_report(p_device uuid, p_data jsonb)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from web_devices where id = p_device and user_id = auth.uid()) then return false; end if;
  insert into pc_status (device_id, user_id, online, data, updated_at)
       values (p_device, auth.uid(), true, coalesce(p_data,'{}'::jsonb), now())
  on conflict (device_id) do update set online = true, data = excluded.data, updated_at = now();
  update web_devices set last_seen = now() where id = p_device;
  return true;
end $$;
revoke all on function public.pc_report(uuid, jsonb) from public, anon;
grant execute on function public.pc_report(uuid, jsonb) to authenticated;

-- LAPTOP (Skyline): offene Aufgaben abholen
create or replace function public.pc_jobs_take(p_device uuid)
returns setof pc_jobs language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from web_devices where id = p_device and user_id = auth.uid()) then return; end if;
  return query
    update pc_jobs set status = 'fertig', done_at = now()
      where id in (select id from pc_jobs where device_id = p_device and status = 'neu'
                    order by id limit 20)
    returning *;
end $$;
revoke all on function public.pc_jobs_take(uuid) from public, anon;
grant execute on function public.pc_jobs_take(uuid) to authenticated;

-- LAPTOP (Skyline): Ergebnis einer Aufgabe zurückmelden (für die Anzeige am Handy)
create or replace function public.pc_job_result(p_id bigint, p_ok boolean, p_result text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  update pc_jobs set status = case when p_ok then 'fertig' else 'fehler' end,
                     result = left(p_result, 500), done_at = now()
    where id = p_id and user_id = auth.uid();
  return found;
end $$;
revoke all on function public.pc_job_result(bigint, boolean, text) from public, anon;
grant execute on function public.pc_job_result(bigint, boolean, text) to authenticated;

-- HANDY: Zustand aller eigenen Laptops holen
create or replace function public.pc_list()
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object(
      'device_id', d.id, 'name', d.name,
      'online', coalesce(s.online,false) and s.updated_at > now() - interval '3 minutes',
      'last_seen', d.last_seen, 'data', coalesce(s.data,'{}'::jsonb), 'updated_at', s.updated_at
    ) order by d.last_seen desc), '[]'::json)
  from web_devices d left join pc_status s on s.device_id = d.id
  where d.user_id = auth.uid();
$$;
revoke all on function public.pc_list() from public, anon;
grant execute on function public.pc_list() to authenticated;

-- HANDY: eine Aufgabe an den Laptop schicken
create or replace function public.pc_send(p_device uuid, p_cmd text, p_arg text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare j bigint;
begin
  if not _pc_cmd_ok(p_cmd) then raise exception 'Unbekannter Befehl'; end if;
  if not exists (select 1 from web_devices where id = p_device and user_id = auth.uid()) then
    raise exception 'Nicht dein Laptop'; end if;
  -- Bremse: höchstens 30 Aufgaben pro Stunde
  if (select count(*) from pc_jobs where user_id = auth.uid() and created_at > now() - interval '1 hour') > 30 then
    raise exception 'Zu viele Aufgaben – bitte kurz warten'; end if;
  insert into pc_jobs (device_id, user_id, cmd, arg)
       values (p_device, auth.uid(), p_cmd, left(p_arg, 300)) returning id into j;
  return j;
end $$;
revoke all on function public.pc_send(uuid, text, text) from public, anon;
grant execute on function public.pc_send(uuid, text, text) to authenticated;

-- HANDY: letzte Ergebnisse (für die Anzeige)
create or replace function public.pc_recent(p_device uuid)
returns setof pc_jobs language sql stable security definer set search_path = public as $$
  select * from pc_jobs where device_id = p_device and user_id = auth.uid()
   order by id desc limit 15;
$$;
revoke all on function public.pc_recent(uuid) from public, anon;
grant execute on function public.pc_recent(uuid) to authenticated;

-- alte erledigte Aufgaben aufräumen
delete from pc_jobs where done_at < now() - interval '7 days';

notify pgrst, 'reload schema';
select '✅ plus80: Laptop & Handy verbunden (Zustand + Aufgaben, nur eigener Account)' as ergebnis;

-- 🏠 Räume: Einladungen zum Annehmen, wer raus ist kommt nur mit neuer Einladung zurück, eigenes Logo, Raum-Radio
alter table public.rooms add column if not exists logo_emoji text;
alter table public.rooms add column if not exists radio jsonb;

create table if not exists public.room_invites (
  chat_id    uuid references public.chats(id) on delete cascade,
  user_id    uuid references public.profiles(id) on delete cascade,
  invited_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (chat_id, user_id)
);
alter table public.room_invites enable row level security;

-- Wer den Raum verlassen hat oder entfernt wurde, kommt mit einem alten Code nicht mehr rein
create table if not exists public.room_out (
  chat_id uuid references public.chats(id) on delete cascade,
  user_id uuid references public.profiles(id) on delete cascade,
  at      timestamptz not null default now(),
  primary key (chat_id, user_id)
);
alter table public.room_out enable row level security;

create or replace function public._room_member_gone() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from rooms where chat_id = old.chat_id) then
    insert into room_out (chat_id, user_id) values (old.chat_id, old.user_id) on conflict (chat_id, user_id) do update set at = now();
  end if;
  return old;
end $$;
drop trigger if exists wz_room_member_gone on public.chat_members;
create trigger wz_room_member_gone after delete on public.chat_members
  for each row execute function public._room_member_gone();
revoke all on function public._room_member_gone() from public, anon, authenticated;

-- 💌 Einladen (Admins – oder alle, wenn der Raum es erlaubt). Der Wuzzo Bot sagt Bescheid.
create or replace function public.room_invite(p_chat uuid, p_users uuid[])
returns integer language plpgsql security definer set search_path = public as $$
declare r rooms; u uuid; n int := 0; v_me text; v_title text;
begin
  select * into r from rooms where chat_id = p_chat;
  if r.chat_id is null then raise exception 'Kein Raum'; end if;
  if not (public._room_admin(p_chat) or (r.invite_mode = 'all' and public._room_member(p_chat))) then raise exception 'Nur Admins dürfen einladen'; end if;
  select coalesce(nullif(display_name,''), 'Jemand') into v_me from profiles where id = auth.uid();
  select title into v_title from chats where id = p_chat;
  foreach u in array coalesce(p_users, '{}') loop
    continue when u is null or u = auth.uid() or u = '00000000-0000-0000-0000-00000000b0b0';
    continue when not exists (select 1 from profiles where id = u and not banned);
    continue when exists (select 1 from chat_members where chat_id = p_chat and user_id = u);
    continue when exists (select 1 from blocks b where (b.blocker_id = u and b.blocked_id = auth.uid()) or (b.blocker_id = auth.uid() and b.blocked_id = u));
    insert into room_invites (chat_id, user_id, invited_by) values (p_chat, u, auth.uid()) on conflict (chat_id, user_id) do update set created_at = now(), invited_by = excluded.invited_by;
    perform public._bot_say(u, '💌 ' || v_me || ' lädt dich in den privaten Raum „' || coalesce(v_title, 'Raum') || '“ ein. Oben in deinen Chats kannst du annehmen oder ablehnen.');
    n := n + 1;
  end loop;
  return n;
end $$;

-- Meine offenen Einladungen
create or replace function public.my_room_invites()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('chat_id', i.chat_id, 'title', c.title, 'theme', r.theme, 'logo_emoji', r.logo_emoji,
           'by', coalesce(nullif(p.display_name,''), 'Jemand'), 'at', i.created_at) order by i.created_at desc), '[]'::jsonb)
  from room_invites i join chats c on c.id = i.chat_id join rooms r on r.chat_id = i.chat_id
  left join profiles p on p.id = i.invited_by
  where i.user_id = auth.uid();
$$;

-- Annehmen / Ablehnen
create or replace function public.room_invite_answer(p_chat uuid, p_ok boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if not exists (select 1 from room_invites where chat_id = p_chat and user_id = me) then raise exception 'Diese Einladung gibt es nicht mehr'; end if;
  delete from room_invites where chat_id = p_chat and user_id = me;
  if not p_ok then return jsonb_build_object('status', 'declined'); end if;
  if exists (select 1 from profiles where id = me and banned) then raise exception 'Kein Zugriff'; end if;
  delete from room_out where chat_id = p_chat and user_id = me;
  insert into chat_members (chat_id, user_id) values (p_chat, me) on conflict do nothing;
  insert into room_events (chat_id, user_id, kind) values (p_chat, me, 'join');
  return jsonb_build_object('status', 'member', 'chat_id', p_chat, 'title', (select title from chats where id = p_chat));
end $$;

-- 🚪 Mit Code beitreten: wer raus ist, braucht eine neue persönliche Einladung
create or replace function public.room_join(p_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r rooms; me uuid := auth.uid();
begin
  select * into r from rooms where invite_code = upper(trim(p_code));
  if r.chat_id is null or r.invite_until < now() then raise exception 'Dieser Einladungs-Code gilt nicht mehr'; end if;
  if exists (select 1 from chat_members where chat_id = r.chat_id and user_id = me) then
    return jsonb_build_object('status', 'member', 'chat_id', r.chat_id);
  end if;
  if exists (select 1 from profiles where id = me and banned) then raise exception 'Kein Zugriff'; end if;
  if exists (select 1 from room_out where chat_id = r.chat_id and user_id = me) then
    raise exception 'Du brauchst eine neue Einladung von einem Admin';
  end if;
  if exists (select 1 from blocks b join chat_members a on a.chat_id = r.chat_id and a.role = 'admin' and a.user_id = b.blocker_id
             where b.blocked_id = me) then
    raise exception 'Dieser Einladungs-Code gilt nicht mehr';
  end if;
  if r.need_approval then
    insert into room_requests (chat_id, user_id) values (r.chat_id, me) on conflict do nothing;
    return jsonb_build_object('status', 'requested', 'chat_id', r.chat_id, 'title', (select title from chats where id = r.chat_id));
  end if;
  insert into chat_members (chat_id, user_id) values (r.chat_id, me) on conflict do nothing;
  insert into room_events (chat_id, user_id, kind) values (r.chat_id, me, 'join');
  return jsonb_build_object('status', 'member', 'chat_id', r.chat_id);
end $$;

-- ✅ Anfrage annehmen hebt „raus“ auf
create or replace function public.room_decide(p_chat uuid, p_user uuid, p_ok boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._room_admin(p_chat) then raise exception 'Nur Admins der Gruppe'; end if;
  if not exists (select 1 from room_requests where chat_id = p_chat and user_id = p_user) then return public.room_get(p_chat); end if;
  delete from room_requests where chat_id = p_chat and user_id = p_user;
  if p_ok then
    delete from room_out where chat_id = p_chat and user_id = p_user;
    insert into chat_members (chat_id, user_id) values (p_chat, p_user) on conflict do nothing;
    insert into room_events (chat_id, user_id, kind) values (p_chat, p_user, 'join');
  end if;
  return public.room_get(p_chat);
end $$;

-- 👥 „Leute hinzufügen“ in einem Raum = persönliche Einladung (nicht einfach reinsetzen)
create or replace function public.add_group_members(p_chat uuid, p_users uuid[])
returns integer language plpgsql security definer set search_path = public as $$
declare
  me     uuid := auth.uid();
  u      uuid;
  n      integer := 0;
  names  text := '';
  v_me   text;
  v_name text;
begin
  if not exists (select 1 from chats where id = p_chat and is_group) then raise exception 'Keine Gruppe'; end if;
  if exists (select 1 from rooms where chat_id = p_chat) then return public.room_invite(p_chat, p_users); end if;
  perform public.ensure_group_admin(p_chat);
  if not public.is_member(p_chat) then raise exception 'Kein Zugriff'; end if;
  foreach u in array coalesce(p_users, '{}') loop
    continue when u is null or u = me or u = '00000000-0000-0000-0000-00000000b0b0';
    continue when not exists (select 1 from profiles where id = u and not banned);
    continue when exists (select 1 from chat_members where chat_id = p_chat and user_id = u);
    continue when exists (select 1 from blocks b where (b.blocker_id = u and b.blocked_id = me)
                                                  or (b.blocker_id = me and b.blocked_id = u));
    insert into chat_members (chat_id, user_id) values (p_chat, u) on conflict do nothing;
    select coalesce(nullif(display_name, ''), 'Jemand') into v_name from profiles where id = u;
    names := names || case when names = '' then '' else ', ' end || v_name;
    n := n + 1;
  end loop;
  if n > 0 then
    select coalesce(nullif(display_name, ''), 'Jemand') into v_me from profiles where id = me;
    perform public.group_note(p_chat, '➕ ' || v_me || ' hat ' || names || ' zur Gruppe hinzugefügt. 👋');
  end if;
  return n;
end $$;

-- 🎨 Logo + 📻 Raum-Radio in den Einstellungen
create or replace function public.room_style(p_chat uuid, p_logo text, p_radio jsonb, p_clear_radio boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._room_admin(p_chat) then raise exception 'Nur Admins der Gruppe'; end if;
  update rooms set
    logo_emoji = case when p_logo is not null then left(nullif(trim(p_logo), ''), 8) else logo_emoji end,
    radio = case when p_clear_radio then null when p_radio is not null and length(p_radio::text) <= 2000 then p_radio else radio end
  where chat_id = p_chat;
  return public.room_extra(p_chat);
end $$;

-- Zusatz-Daten (Logo, Radio, Art, Rechte) – getrennt, damit room_get unverändert bleibt
create or replace function public.room_extra(p_chat uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when public._room_member(p_chat) then
    (select jsonb_build_object('kind', kind, 'logo_emoji', logo_emoji, 'radio', radio, 'chat_mode', chat_mode,
       'invites', case when public._room_admin(p_chat) then (select coalesce(jsonb_agg(jsonb_build_object('user_id', i.user_id,
          'name', coalesce(nullif(p.display_name,''), 'Wuzzo-Nutzer'))), '[]'::jsonb) from room_invites i join profiles p on p.id = i.user_id where i.chat_id = p_chat)
       else '[]'::jsonb end)
     from rooms where chat_id = p_chat)
  end;
$$;

-- my_rooms: auch Art (dev/normal) und Logo
create or replace function public.my_rooms()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('chat_id', r.chat_id, 'theme', r.theme, 'color', r.color, 'kind', r.kind,
    'logo_emoji', r.logo_emoji, 'no_forward', r.no_forward, 'chat_mode', r.chat_mode, 'is_admin', m.role = 'admin',
    'title', (select title from chats where id = r.chat_id))), '[]'::jsonb)
  from rooms r join chat_members m on m.chat_id = r.chat_id and m.user_id = auth.uid();
$$;

do $$ declare f text; begin
  foreach f in array array['room_invite(uuid,uuid[])','my_room_invites()','room_invite_answer(uuid,boolean)',
    'room_style(uuid,text,jsonb,boolean)','room_extra(uuid)','my_rooms()','room_join(text)','room_decide(uuid,uuid,boolean)',
    'add_group_members(uuid,uuid[])'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
notify pgrst, 'reload schema';
select '✅ plus78 Einladungen, Logo, Raum-Radio eingetragen' as ergebnis;

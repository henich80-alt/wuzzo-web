-- 🏠 Beta: Rechte im privaten Raum vollständig – wer darf schreiben, Weiterleiten-Sperre, Blitzgruß-Schutz
alter table public.rooms add column if not exists chat_mode text not null default 'all';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'rooms_chat_mode_check') then
    alter table public.rooms add constraint rooms_chat_mode_check check (chat_mode in ('all','admins'));
  end if;
end $$;

-- ✍️ „Nur Admins schreiben“ wird auf dem Server durchgesetzt (nicht nur in der App)
create or replace function public._room_write_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.sender_id is null or new.sender_id = '00000000-0000-0000-0000-00000000b0b0' then return new; end if;
  if exists (select 1 from rooms r where r.chat_id = new.chat_id and r.chat_mode = 'admins')
     and not exists (select 1 from chat_members m where m.chat_id = new.chat_id and m.user_id = new.sender_id and m.role = 'admin') then
    raise exception 'In diesem Raum schreiben nur Admins';
  end if;
  return new;
end $$;
drop trigger if exists wz_room_write_guard on public.messages;
create trigger wz_room_write_guard before insert on public.messages
  for each row execute function public._room_write_guard();

-- Einstellungen: chat_mode dazu
create or replace function public.room_update(p_chat uuid, p_set jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._room_admin(p_chat) then raise exception 'Nur Admins der Gruppe'; end if;
  update rooms set
    theme = coalesce(p_set->>'theme', theme),
    color = coalesce(p_set->>'color', color),
    banner = left(coalesce(nullif(trim(p_set->>'banner'),''), banner), 40),
    welcome = case when p_set ? 'welcome' then left(nullif(trim(p_set->>'welcome'),''), 300) else welcome end,
    write_mode = coalesce(p_set->>'write_mode', write_mode),
    invite_mode = coalesce(p_set->>'invite_mode', invite_mode),
    chat_mode = coalesce(p_set->>'chat_mode', chat_mode),
    need_approval = coalesce((p_set->>'need_approval')::boolean, need_approval),
    no_forward = coalesce((p_set->>'no_forward')::boolean, no_forward)
  where chat_id = p_chat;
  return public.room_get(p_chat) || jsonb_build_object('chat_mode', (select chat_mode from rooms where chat_id = p_chat));
end $$;

-- my_rooms: auch Rechte mitschicken (App sperrt Weiterleiten / zeigt Hinweis)
create or replace function public.my_rooms()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('chat_id', r.chat_id, 'theme', r.theme, 'color', r.color,
    'no_forward', r.no_forward, 'chat_mode', r.chat_mode, 'is_admin', m.role = 'admin')), '[]'::jsonb)
  from rooms r join chat_members m on m.chat_id = r.chat_id and m.user_id = auth.uid();
$$;

-- ⚡ Blitzgruß nur, wer schreiben darf – und nie an jemanden, der blockiert ist / blockiert hat
create or replace function public.room_blitz(p_chat uuid, p_target uuid, p_emoji text default '👋')
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not public._room_member(p_chat) then raise exception 'Kein Zugriff'; end if;
  if coalesce((select banned from profiles where id = auth.uid()), false) then raise exception 'Kein Zugriff'; end if;
  if p_target = auth.uid() then raise exception 'Dich selbst kannst du nicht grüßen 😉'; end if;
  if not exists (select 1 from chat_members where chat_id = p_chat and user_id = p_target) then raise exception 'Nicht im Raum'; end if;
  if exists (select 1 from blocks b where (b.blocker_id = auth.uid() and b.blocked_id = p_target)
                                     or (b.blocker_id = p_target and b.blocked_id = auth.uid())) then
    raise exception 'Das ist gerade nicht möglich';
  end if;
  if exists (select 1 from rooms r where r.chat_id = p_chat and r.chat_mode = 'admins') and not public._room_admin(p_chat) then
    raise exception 'In diesem Raum schreiben nur Admins';
  end if;
  if exists (select 1 from room_events where chat_id = p_chat and user_id = auth.uid() and target = p_target and kind = 'blitz'
             and created_at > now() - interval '1 hour') then
    raise exception 'Du hast gerade erst gegrüßt – in einer Stunde wieder';
  end if;
  insert into room_events (chat_id, user_id, target, kind) values (p_chat, auth.uid(), p_target, 'blitz');
  insert into messages (chat_id, sender_id, body, effect, effect_data)
  values (p_chat, auth.uid(), '⚡ Blitzgruß!', 'nudge',
          jsonb_build_object('blitz', left(coalesce(nullif(p_emoji,''), '👋'), 8), 'to', p_target));
  return public.room_get(p_chat);
end $$;

-- 🚪 Beitritt: gesperrte Konten nie, und nicht, wer von einem Admin des Raums blockiert wurde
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

revoke all on function public._room_write_guard() from public, anon, authenticated;
notify pgrst, 'reload schema';
select '✅ plus77 Raum-Rechte eingetragen' as ergebnis;

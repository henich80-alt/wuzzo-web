-- plus79: Entwickler-Raum + Räume anlegen NUR für den Programmierer (admin_role = 'programmierer'),
-- nicht für Panel-Helfer (is_admin). Versehentlich angelegte, leere Entwickler-Räume der Helfer wieder entfernen.

create or replace function public.room_create(p_chat uuid, p_theme text default 'krone', p_color text default '#B48CFF',
  p_banner text default 'Welcome', p_welcome text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from profiles where id = auth.uid() and admin_role = 'programmierer') then raise exception 'Private Räume sind noch in der Testphase'; end if;
  if not exists (select 1 from chats where id = p_chat and is_group) then raise exception 'Keine Gruppe'; end if;
  if not public._room_admin(p_chat) then raise exception 'Nur Admins der Gruppe'; end if;
  insert into rooms (chat_id, theme, color, banner, welcome, invite_code, invite_until, created_by)
  values (p_chat, coalesce(p_theme,'krone'), coalesce(p_color,'#B48CFF'), left(coalesce(nullif(trim(p_banner),''),'Welcome'), 40),
          left(nullif(trim(p_welcome),''), 300), public._room_code(), now() + interval '7 days', auth.uid())
  on conflict (chat_id) do update set theme = excluded.theme, color = excluded.color, banner = excluded.banner, welcome = excluded.welcome;
  insert into room_events (chat_id, user_id, kind) values (p_chat, auth.uid(), 'create');
  return public.room_get(p_chat);
end $$;


create or replace function public.room_auto()
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c uuid;
begin
  if not exists (select 1 from profiles where id = auth.uid() and admin_role = 'programmierer') then return null; end if;
  select r.chat_id into c from rooms r join chat_members m on m.chat_id = r.chat_id and m.user_id = me
    where r.kind = 'dev' order by r.created_at limit 1;
  if c is not null then return c; end if;
  insert into chats (is_group, title, created_by) values (true, '💎 Entwickler-Raum', me) returning id into c;
  insert into chat_members (chat_id, user_id, role) values (c, me, 'admin');
  insert into rooms (chat_id, kind, theme, banner, welcome, need_approval, invite_mode, invite_code, invite_until, created_by)
  values (c, 'dev', 'gold', 'Welcome', 'Schön, dass du da bist! 💜', true, 'admins', public._room_code(), now() + interval '7 days', me);
  insert into room_events (chat_id, user_id, kind) values (c, me, 'create');
  return c;
end $$;

-- leere Entwickler-Räume von Nicht-Programmierern entfernen (nur Ersteller drin, keine Nachrichten)
do $$ declare c uuid; begin
  for c in select r.chat_id from rooms r join profiles p on p.id = r.created_by
           where r.kind = 'dev' and coalesce(p.admin_role,'') <> 'programmierer'
             and (select count(*) from chat_members m where m.chat_id = r.chat_id) <= 1
             and not exists (select 1 from messages x where x.chat_id = r.chat_id) loop
    delete from room_events where chat_id = c;
    delete from rooms where chat_id = c;
    delete from chat_members where chat_id = c;
    delete from chats where id = c;
  end loop;
end $$;

notify pgrst, 'reload schema';
select '✅ plus79 nur Programmierer' as ergebnis,
  (select count(*) from rooms where kind = 'dev') as entwickler_raeume;

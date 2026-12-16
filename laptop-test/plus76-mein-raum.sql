-- 💎 Entwickler-Raum: nur für den Entwickler, für andere unsichtbar. Andere kommen nur per Einladung hinein.
alter table public.rooms add column if not exists kind text not null default 'normal';

create or replace function public.room_auto()
returns uuid language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); c uuid;
begin
  if not public.is_admin() then return null; end if;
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
revoke all on function public.room_auto() from public, anon;
grant execute on function public.room_auto() to authenticated;

-- Gleich jetzt für jeden Entwickler ohne Entwickler-Raum anlegen
do $$ declare p record; c uuid; begin
  for p in select id from profiles where is_admin and not exists (
      select 1 from rooms r join chat_members m on m.chat_id = r.chat_id and m.user_id = profiles.id where r.kind = 'dev') loop
    insert into chats (is_group, title, created_by) values (true, '💎 Entwickler-Raum', p.id) returning id into c;
    insert into chat_members (chat_id, user_id, role) values (c, p.id, 'admin');
    insert into rooms (chat_id, kind, theme, banner, welcome, need_approval, invite_mode, invite_code, invite_until, created_by)
    values (c, 'dev', 'gold', 'Welcome', 'Schön, dass du da bist! 💜', true, 'admins', public._room_code(), now() + interval '7 days', p.id);
    insert into room_events (chat_id, user_id, kind) values (c, p.id, 'create');
  end loop;
end $$;
select '✅ plus76: Entwickler-Raum angelegt' as ergebnis, count(*) filter (where kind = 'dev') as entwickler_raeume from rooms;

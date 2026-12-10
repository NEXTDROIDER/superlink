-- Superlink, обновление 8: ответы, реакции и уведомления. Запустить ОДИН раз в SQL Editor.

-- ===== Ответы на сообщения =====
-- Без внешнего ключа: если оригинал удалят, в ответе будет «Сообщение удалено»
alter table public.messages       add column reply_to bigint;
alter table public.group_messages add column reply_to bigint;
grant insert (reply_to) on public.messages, public.group_messages to authenticated;

-- Отвечать можно только на сообщение из этого же чата.
-- Проверка AFTER: сначала отрабатывают права доступа, и чужие чаты так не прощупать
create function private.check_reply() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  perform 1 from public.messages m where m.id = new.reply_to
    and ((m.sender = new.sender and m.recipient = new.recipient) or
         (m.sender = new.recipient and m.recipient = new.sender));
  if not found then raise exception 'reply not allowed'; end if;
  return null;
end $$;

create function private.check_group_reply() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  perform 1 from public.group_messages m where m.id = new.reply_to and m.group_id = new.group_id;
  if not found then raise exception 'reply not allowed'; end if;
  return null;
end $$;

create trigger messages_reply after insert on public.messages
  for each row when (new.reply_to is not null) execute function private.check_reply();
create trigger group_messages_reply after insert on public.group_messages
  for each row when (new.reply_to is not null) execute function private.check_group_reply();

-- ===== Реакции: одна от человека на сообщение, emoji = null значит «убрал» =====
create table public.reactions (
  message_id bigint not null references public.messages(id) on delete cascade,
  user_id    uuid   not null references public.profiles(id) on delete cascade,
  emoji      text   check (emoji in ('👍','❤️','🤡','😂','🔥','😮','😢','😡','👎','🎉','💯','🙏')),
  primary key (message_id, user_id)
);
create table public.group_reactions (
  message_id bigint not null references public.group_messages(id) on delete cascade,
  user_id    uuid   not null references public.profiles(id) on delete cascade,
  emoji      text   check (emoji in ('👍','❤️','🤡','😂','🔥','😮','😢','😡','👎','🎉','💯','🙏')),
  primary key (message_id, user_id)
);

revoke all on public.reactions, public.group_reactions from anon, authenticated;
grant select, insert, update on public.reactions, public.group_reactions to authenticated;
alter table public.reactions enable row level security;
alter table public.group_reactions enable row level security;

-- личка: только двое участников переписки
create policy "reactions: chat reads" on public.reactions for select to authenticated
  using (exists (select 1 from public.messages m where m.id = message_id));
create policy "reactions: add own" on public.reactions for insert to authenticated
  with check (user_id = (select auth.uid())
              and exists (select 1 from public.messages m where m.id = message_id));
create policy "reactions: change own" on public.reactions for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid())
              and exists (select 1 from public.messages m where m.id = message_id));

-- группы: участники. Каналы: подписчики не видят, КТО поставил (только общее число)
create policy "group reactions: read" on public.group_reactions for select to authenticated
  using (user_id = (select auth.uid()) or exists (
    select 1 from public.group_messages m where m.id = message_id
      and (not private.is_channel(m.group_id) or private.is_owner(m.group_id))));
create policy "group reactions: add own" on public.group_reactions for insert to authenticated
  with check (user_id = (select auth.uid())
              and exists (select 1 from public.group_messages m where m.id = message_id));
create policy "group reactions: change own" on public.group_reactions for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid())
              and exists (select 1 from public.group_messages m where m.id = message_id));

create function public.reactions_for(in_group boolean, ids bigint[])
  returns table (message_id bigint, emoji text, total bigint, mine boolean)
  language sql stable security definer set search_path = '' as
$$
  select r.message_id, r.emoji, count(*), bool_or(r.user_id = auth.uid())
  from public.reactions r join public.messages m on m.id = r.message_id
  where not in_group and r.message_id = any(ids[1:300]) and r.emoji is not null
    and auth.uid() in (m.sender, m.recipient)
  group by 1, 2
  union all
  select r.message_id, r.emoji, count(*), bool_or(r.user_id = auth.uid())
  from public.group_reactions r join public.group_messages m on m.id = r.message_id
  where in_group and r.message_id = any(ids[1:300]) and r.emoji is not null
    and private.is_member(m.group_id)
  group by 1, 2
  order by 1, 3 desc, 2
$$;
revoke execute on function public.reactions_for(boolean, bigint[]) from public, anon;
grant execute on function public.reactions_for(boolean, bigint[]) to authenticated;

alter publication supabase_realtime add table public.reactions, public.group_reactions;

-- ===== Уведомления на телефон через приложение ntfy =====
-- В уведомлении только имя отправителя или название группы, БЕЗ текста сообщения
create extension if not exists pg_net with schema extensions;

create table private.notify (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  topic   text not null unique,          -- секретный канал, знает только владелец
  groups  boolean not null default false
);
create table private.notify_last (
  user_id uuid not null references public.profiles(id) on delete cascade,
  chat    uuid not null,
  at      timestamptz not null,
  primary key (user_id, chat)
);
revoke all on private.notify, private.notify_last from public, anon, authenticated;
alter table private.notify enable row level security;
alter table private.notify_last enable row level security;

-- не чаще одного уведомления в 30 секунд из одного чата
create function private.may_notify(u uuid, c uuid) returns boolean
  language plpgsql security definer set search_path = '' as
$$
begin
  insert into private.notify_last as l (user_id, chat, at) values (u, c, now())
  on conflict (user_id, chat) do update set at = now()
    where l.at <= now() - interval '30 seconds';
  return found;
end $$;

create function private.push(topic text, message text, priority int) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  perform net.http_post(
    url  := 'https://ntfy.sh/',
    body := jsonb_build_object('topic', topic, 'title', 'Superlink', 'message', message, 'priority', priority));
end $$;

create function private.notify_message() returns trigger
  language plpgsql security definer set search_path = '' as
$$
declare to_topic text; who text;
begin
  select n.topic into to_topic from private.notify n where n.user_id = new.recipient;
  if to_topic is not null and new.sender <> new.recipient and private.may_notify(new.recipient, new.sender) then
    select coalesce(p.display_name, p.username) into who from public.profiles p where p.id = new.sender;
    perform private.push(to_topic, '💬 Новое сообщение от ' || who, 5);
  end if;
  return null;
exception when others then
  return null;   -- сбой уведомления не должен мешать отправке сообщения
end $$;

create function private.notify_group_message() returns trigger
  language plpgsql security definer set search_path = '' as
$$
declare s record; room record;
begin
  select g.name, g.is_channel into room from public.groups g where g.id = new.group_id;
  for s in
    select n.user_id, n.topic from private.notify n
    join public.group_members m on m.user_id = n.user_id
    where m.group_id = new.group_id and n.groups and n.user_id <> new.sender
    limit 50
  loop
    if private.may_notify(s.user_id, new.group_id) then
      perform private.push(s.topic,
        case when room.is_channel then '📣 Новый пост в канале «' else '👥 Новое сообщение в группе «' end || room.name || '»',
        case when room.is_channel then 3 else 4 end);
    end if;
  end loop;
  return null;
exception when others then
  return null;
end $$;

create trigger messages_notify after insert on public.messages
  for each row execute function private.notify_message();
create trigger group_messages_notify after insert on public.group_messages
  for each row execute function private.notify_group_message();

revoke execute on function private.may_notify(uuid, uuid), private.push(text, text, int)
  from public, anon, authenticated;

create function public.my_notifications() returns table (topic text, groups boolean)
  language sql stable security definer set search_path = '' as
$$ select n.topic, n.groups from private.notify n where n.user_id = auth.uid() $$;

create function public.enable_notifications() returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  insert into private.notify (user_id, topic)
  values (auth.uid(), 'sg_' || replace(gen_random_uuid()::text, '-', ''))
  on conflict (user_id) do nothing;
end $$;

create function public.set_group_notifications(value boolean) returns void
  language sql security definer set search_path = '' as
$$ update private.notify set groups = value where user_id = auth.uid() $$;

create function public.disable_notifications() returns void
  language sql security definer set search_path = '' as
$$ delete from private.notify where user_id = auth.uid() $$;

create function public.test_notification() returns void
  language plpgsql security definer set search_path = '' as
$$
declare to_topic text;
begin
  select n.topic into to_topic from private.notify n where n.user_id = auth.uid();
  if to_topic is null then raise exception 'not allowed'; end if;
  if not private.may_notify(auth.uid(), auth.uid()) then raise exception 'slow down'; end if;
  perform private.push(to_topic, '✅ Проверка: уведомления работают', 5);
end $$;

revoke execute on function public.my_notifications(), public.enable_notifications(),
  public.set_group_notifications(boolean), public.disable_notifications(), public.test_notification()
  from public, anon;
grant execute on function public.my_notifications(), public.enable_notifications(),
  public.set_group_notifications(boolean), public.disable_notifications(), public.test_notification()
  to authenticated;

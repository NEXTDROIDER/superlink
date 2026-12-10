-- Superlink, обновление 9: блокировки и жалобы. Запустить ОДИН раз в SQL Editor.

-- ===== Блокировки =====
create table public.blocks (
  blocker    uuid not null references public.profiles(id) on delete cascade,
  blocked    uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked),
  check (blocker <> blocked)
);
create index blocks_blocked_idx on public.blocks (blocked);
revoke all on public.blocks from anon, authenticated;
grant select on public.blocks to authenticated;
alter table public.blocks enable row level security;
-- свой список видит только тот, кто блокировал; заблокированный об этом не узнаёт из списков
create policy "blocks: read own" on public.blocks
  for select to authenticated using (blocker = (select auth.uid()));

create function private.i_blocked(u uuid) returns boolean
  language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.blocks where blocker = (select auth.uid()) and blocked = u) $$;

-- сообщения заблокированного человека не видны тому, кто его заблокировал (в личке и в группах)
drop policy "messages: read own" on public.messages;
create policy "messages: read own" on public.messages
  for select to authenticated
  using (sender = (select auth.uid())
         or (recipient = (select auth.uid()) and not private.i_blocked(sender)));

drop policy "group messages: members read" on public.group_messages;
create policy "group messages: members read" on public.group_messages
  for select to authenticated
  using (private.is_member(group_id)
         and (sender = (select auth.uid()) or not private.i_blocked(sender)));

-- писать тому, кто тебя заблокировал, нельзя
create function private.reject_blocked() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  if exists (select 1 from public.blocks where blocker = new.recipient and blocked = new.sender) then
    raise exception 'blocked';
  end if;
  return new;
end $$;
create trigger messages_blocked before insert on public.messages
  for each row execute function private.reject_blocked();

-- в группе заблокированному автору не приходят уведомления о чужих постах
create or replace function private.notify_group_message() returns trigger
  language plpgsql security definer set search_path = '' as
$$
declare s record; room record;
begin
  select g.name, g.is_channel into room from public.groups g where g.id = new.group_id;
  for s in
    select n.user_id, n.topic from private.notify n
    join public.group_members m on m.user_id = n.user_id
    where m.group_id = new.group_id and n.groups and n.user_id <> new.sender
      and not exists (select 1 from public.blocks b where b.blocker = n.user_id and b.blocked = new.sender)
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

create function public.block_user(u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if auth.uid() is null or u = auth.uid() or not exists (select 1 from public.profiles where id = u) then
    raise exception 'not allowed';
  end if;
  insert into public.blocks (blocker, blocked) values (auth.uid(), u) on conflict do nothing;
end $$;

create function public.unblock_user(u uuid) returns void
  language sql security definer set search_path = '' as
$$ delete from public.blocks where blocker = auth.uid() and blocked = u $$;

-- ===== Жалобы: читать их можете только вы, в панели Supabase (Table Editor -> reports) =====
create table public.reports (
  id              bigint generated always as identity primary key,
  reporter        uuid not null references public.profiles(id) on delete cascade,
  target          uuid references public.profiles(id) on delete set null,   -- человек, на которого жалоба
  target_username text,                                                      -- ник на момент жалобы
  reason          text not null check (reason in ('spam', 'abuse', 'adult', 'violence', 'scam', 'other')),
  details         text check (char_length(details) <= 500),
  in_group        uuid,                 -- группа или канал, если жалоба оттуда
  message_id      bigint,
  message_body    text,                 -- копия сообщения: автор мог его удалить
  message_kind    text,
  message_media   text,
  status          text not null default 'new' check (status in ('new', 'seen', 'done')),
  created_at      timestamptz not null default now()
);
create index reports_status_idx on public.reports (status, id desc);
revoke all on public.reports from anon, authenticated;
alter table public.reports enable row level security;

create function public.report_user(
  target_id uuid, why text, note text default null, msg bigint default null, grp uuid default null
) returns void
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); uname text; m_body text; m_kind text; m_media text;
begin
  if me is null or target_id = me then raise exception 'not allowed'; end if;
  select p.username into uname from public.profiles p where p.id = target_id;
  if uname is null then raise exception 'not allowed'; end if;
  if msg is not null then   -- жалоба на сообщение: оно должно быть реально адресовано вам
    if grp is null then
      select m.body, m.kind, m.media into m_body, m_kind, m_media from public.messages m
        where m.id = msg and m.sender = target_id and m.recipient = me;
    else
      select m.body, m.kind, m.media into m_body, m_kind, m_media from public.group_messages m
        where m.id = msg and m.group_id = grp and m.sender = target_id and private.is_member(grp);
    end if;
    if not found then raise exception 'not allowed'; end if;
    if exists (select 1 from public.reports r
               where r.reporter = me and r.message_id = msg and r.in_group is not distinct from grp) then
      return;   -- повторная жалоба на то же сообщение
    end if;
  end if;
  if (select count(*) from public.reports r where r.reporter = me and r.created_at > now() - interval '1 day') >= 10 then
    raise exception 'too many reports';
  end if;
  insert into public.reports (reporter, target, target_username, reason, details,
                              in_group, message_id, message_body, message_kind, message_media)
  values (me, target_id, uname, why, nullif(trim(note), ''), grp, msg, m_body, m_kind, m_media);
end $$;

revoke execute on function public.block_user(uuid), public.unblock_user(uuid),
  public.report_user(uuid, text, text, bigint, uuid) from public, anon;
grant execute on function public.block_user(uuid), public.unblock_user(uuid),
  public.report_user(uuid, text, text, bigint, uuid) to authenticated;

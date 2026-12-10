-- Superlink, обновление 20: вкладка «Обзор» (каталог групп). Запустить ОДИН раз в SQL Editor,
-- после update19. Без этого обновления «Обзор» работает, но блок «Все группы Superlink» пишет, что нужен update 20.
--
-- Что видно в каталоге:
--   * каналы: все, как и раньше в поиске (у канала всегда есть публичный @адрес);
--   * группы: только те, чей создатель включил «Показывать в Обзоре». По умолчанию все группы закрыты.
-- В каталог попадают только название, адрес, аватарка и число участников. Список участников остаётся закрытым.

alter table public.groups add column if not exists discoverable boolean not null default false;

create or replace function public.discover_groups(q text default '', lim int default 60)
  returns table (id uuid, name text, handle text, avatar text, is_channel boolean, members bigint)
  language sql stable security definer set search_path = '' as
$$
  select g.id, g.name, g.handle, g.avatar, g.is_channel,
         (select count(*) from public.group_members m where m.group_id = g.id)
  from public.groups g
  where auth.uid() is not null
    and (g.is_channel or g.discoverable)
    and (coalesce(q, '') = ''
         or position(lower(q) in lower(g.name)) > 0
         or position(lower(q) in coalesce(g.handle, '')) > 0)
  order by 6 desc, g.created_at desc
  limit least(greatest(coalesce(lim, 60), 1), 100)
$$;

-- вступить в открытую группу без приглашения (в каналы по-прежнему вступают через join_channel)
create or replace function public.join_open_group(g uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  perform 1 from public.groups where id = g and discoverable and not is_channel for update;
  if not found then raise exception 'not allowed'; end if;
  if (select count(*) from public.group_members where group_id = g) >= 100 then raise exception 'too many members'; end if;
  insert into public.group_members (group_id, user_id) values (g, auth.uid()) on conflict do nothing;
end $$;

-- включить или выключить показ группы в Обзоре может только её создатель
create or replace function public.set_group_discoverable(g uuid, value boolean) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  update public.groups set discoverable = coalesce(value, false)
    where id = g and owner = auth.uid() and not is_channel;
  if not found then raise exception 'only owner'; end if;
end $$;

revoke execute on function public.discover_groups(text, int), public.join_open_group(uuid),
  public.set_group_discoverable(uuid, boolean) from public, anon;
grant execute on function public.discover_groups(text, int), public.join_open_group(uuid),
  public.set_group_discoverable(uuid, boolean) to authenticated;

-- НЕ обязательно. Если нужно показать в Обзоре ВСЕ уже существующие группы (их участники не спрашивались),
-- раскомментируйте строку ниже. Лучше этого не делать: пусть создатели включают показ сами.
-- update public.groups set discoverable = true where not is_channel;

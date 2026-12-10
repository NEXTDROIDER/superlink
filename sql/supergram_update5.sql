-- Superlink, обновление 5: аватарки групп и каналы. Запустить ОДИН раз в SQL Editor.

alter table public.groups
  add column is_channel boolean not null default false,
  add column handle     text unique check (handle ~ '^[a-z0-9_]{3,20}$'),
  add column avatar     text,
  add constraint group_avatar_path check (avatar ~ ('^groups/' || id::text || '/[0-9]+\.jpg$'));

create function private.is_owner(g uuid) returns boolean
  language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.groups where id = g and owner = (select auth.uid())) $$;

create function private.is_channel(g uuid) returns boolean
  language sql stable security definer set search_path = '' as
$$ select coalesce((select is_channel from public.groups where id = g), false) $$;

-- в группе пишут все участники, в канале только автор
create function private.can_post(g uuid) returns boolean
  language sql stable security definer set search_path = '' as
$$ select private.is_member(g) and (not private.is_channel(g) or private.is_owner(g)) $$;

-- подписчики канала не видят друг друга
drop policy "members: members read" on public.group_members;
create policy "members: members read" on public.group_members
  for select to authenticated
  using (user_id = (select auth.uid()) or private.is_owner(group_id)
         or (private.is_member(group_id) and not private.is_channel(group_id)));

drop policy "group messages: members send" on public.group_messages;
create policy "group messages: members send" on public.group_messages
  for insert to authenticated
  with check (sender = (select auth.uid()) and private.can_post(group_id));

drop policy "media: group send" on storage.objects;
create policy "media: group send" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'media' and
    case when (storage.foldername(name))[1] = 'groups'
         then private.can_post(((storage.foldername(name))[2])::uuid)
              and (storage.foldername(name))[3] = (select auth.uid())::text
         else false end);

-- менять аватарку может только создатель
grant update (avatar) on public.groups to authenticated;
create policy "groups: owner edits" on public.groups
  for update to authenticated
  using (owner = (select auth.uid())) with check (owner = (select auth.uid()));

create policy "avatars: group owner" on storage.objects
  for all to authenticated
  using (bucket_id = 'avatars' and
    case when (storage.foldername(name))[1] = 'groups'
         then private.is_owner(((storage.foldername(name))[2])::uuid) else false end)
  with check (bucket_id = 'avatars' and
    case when (storage.foldername(name))[1] = 'groups'
         then private.is_owner(((storage.foldername(name))[2])::uuid) else false end);

create function public.create_channel(channel_name text, channel_handle text) returns uuid
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); g uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  insert into public.groups (name, owner, is_channel, handle)
    values (trim(channel_name), me, true, channel_handle) returning id into g;
  insert into public.group_members (group_id, user_id) values (g, me);
  return g;
end $$;

create function public.join_channel(g uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if auth.uid() is null or not private.is_channel(g) then raise exception 'not allowed'; end if;
  insert into public.group_members (group_id, user_id) values (g, auth.uid()) on conflict do nothing;
end $$;

create function public.search_channels(q text)
  returns table (id uuid, name text, handle text, avatar text, subscribers bigint)
  language sql stable security definer set search_path = '' as
$$
  select c.id, c.name, c.handle, c.avatar,
         (select count(*) from public.group_members m where m.group_id = c.id)
  from public.groups c
  where auth.uid() is not null and c.is_channel and char_length(q) >= 2
    and (position(lower(q) in c.handle) > 0 or position(lower(q) in lower(c.name)) > 0)
  order by 5 desc limit 20
$$;

create function public.member_count(g uuid) returns bigint
  language sql stable security definer set search_path = '' as
$$ select count(*) from public.group_members where group_id = g and private.is_member(g) $$;

-- в канал нельзя добавить насильно: только сам подписываешься
create or replace function public.add_member(g uuid, u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  perform 1 from public.groups where id = g and owner = auth.uid() and not is_channel for update;
  if not found then raise exception 'only owner'; end if;
  if (select count(*) from public.group_members where group_id = g) >= 100 then raise exception 'too many members'; end if;
  insert into public.group_members (group_id, user_id) values (g, u) on conflict do nothing;
end $$;

-- если автор канала уходит, канал удаляется; в группе права переходят дальше
create or replace function public.remove_member(g uuid, u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); boss uuid; chan boolean; heir uuid;
begin
  select owner, is_channel into boss, chan from public.groups where id = g for update;
  if me is null or boss is null or (u <> me and boss <> me) then raise exception 'not allowed'; end if;
  if chan and u = boss then delete from public.groups where id = g; return; end if;
  delete from public.group_members where group_id = g and user_id = u;
  if u = boss then
    select user_id into heir from public.group_members where group_id = g order by added_at, user_id limit 1;
    if heir is null then delete from public.groups where id = g;
    else update public.groups set owner = heir where id = g; end if;
  end if;
end $$;

revoke execute on function public.create_channel(text, text), public.join_channel(uuid),
  public.search_channels(text), public.member_count(uuid) from public, anon;
grant execute on function public.create_channel(text, text), public.join_channel(uuid),
  public.search_channels(text), public.member_count(uuid) to authenticated;

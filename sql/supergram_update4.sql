-- Superlink, обновление 4: группы. Запустить ОДИН раз в SQL Editor.

create table public.groups (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (char_length(name) between 1 and 50),
  owner      uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table public.group_members (
  group_id uuid not null references public.groups(id) on delete cascade,
  user_id  uuid not null references public.profiles(id) on delete cascade,
  added_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create index group_members_user_idx on public.group_members (user_id);

create table public.group_messages (
  id         bigint generated always as identity primary key,
  group_id   uuid not null references public.groups(id) on delete cascade,
  sender     uuid not null references public.profiles(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 4000),
  kind       text not null default 'text' check (kind in ('text', 'photo', 'sticker')),
  media      text,
  created_at timestamptz not null default now(),
  constraint media_matches_group check (
    (kind = 'text' and media is null) or
    (kind <> 'text' and media is not null and
     media ~ ('^groups/' || group_id::text || '/' || sender::text || '/[0-9]+\.(jpg|webp|png)$'))
  )
);
create index group_messages_group_idx on public.group_messages (group_id, id);

-- Проверка «я участник?» (в закрытой схеме, чтобы её нельзя было вызвать снаружи)
create schema if not exists private;
grant usage on schema private to authenticated;
create function private.is_member(g uuid) returns boolean
  language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.group_members where group_id = g and user_id = (select auth.uid())) $$;

-- Читать могут только участники. Менять состав — только через функции ниже
revoke all on public.groups, public.group_members, public.group_messages from anon, authenticated;
grant select on public.groups, public.group_members, public.group_messages to authenticated;
grant insert (group_id, sender, body, kind, media) on public.group_messages to authenticated;

alter table public.groups enable row level security;
alter table public.group_members enable row level security;
alter table public.group_messages enable row level security;

create policy "groups: members read" on public.groups
  for select to authenticated using (private.is_member(id));
create policy "members: members read" on public.group_members
  for select to authenticated using (private.is_member(group_id));
create policy "group messages: members read" on public.group_messages
  for select to authenticated using (private.is_member(group_id));
create policy "group messages: members send" on public.group_messages
  for insert to authenticated
  with check (sender = (select auth.uid()) and private.is_member(group_id));

create function public.create_group(group_name text, member_ids uuid[]) returns uuid
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); g uuid;
begin
  if me is null then raise exception 'not signed in'; end if;
  if coalesce(array_length(member_ids, 1), 0) > 99 then raise exception 'too many members'; end if;
  insert into public.groups (name, owner) values (trim(group_name), me) returning id into g;
  insert into public.group_members (group_id, user_id)
    select g, p.id from public.profiles p where p.id = me or p.id = any(member_ids);
  return g;
end $$;

-- добавить участника может только создатель
create function public.add_member(g uuid, u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  perform 1 from public.groups where id = g and owner = auth.uid() for update;
  if not found then raise exception 'only owner'; end if;
  if (select count(*) from public.group_members where group_id = g) >= 100 then raise exception 'too many members'; end if;
  insert into public.group_members (group_id, user_id) values (g, u) on conflict do nothing;
end $$;

-- выйти может каждый; убрать другого — только создатель
create function public.remove_member(g uuid, u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); boss uuid; heir uuid;
begin
  select owner into boss from public.groups where id = g for update;
  if me is null or boss is null or (u <> me and boss <> me) then raise exception 'not allowed'; end if;
  delete from public.group_members where group_id = g and user_id = u;
  if u = boss then   -- создатель ушёл: передаём группу самому давнему участнику
    select user_id into heir from public.group_members where group_id = g order by added_at, user_id limit 1;
    if heir is null then delete from public.groups where id = g;
    else update public.groups set owner = heir where id = g; end if;
  end if;
end $$;

revoke execute on function public.create_group(text, uuid[]), public.add_member(uuid, uuid),
  public.remove_member(uuid, uuid) from public, anon;
grant execute on function public.create_group(text, uuid[]), public.add_member(uuid, uuid),
  public.remove_member(uuid, uuid) to authenticated;

-- Фото и стикеры в группах: файлы видят только участники
create policy "media: group send" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'media' and
    case when (storage.foldername(name))[1] = 'groups'
         then private.is_member(((storage.foldername(name))[2])::uuid)
              and (storage.foldername(name))[3] = (select auth.uid())::text
         else false end);
create policy "media: group read" on storage.objects
  for select to authenticated
  using (bucket_id = 'media' and
    case when (storage.foldername(name))[1] = 'groups'
         then private.is_member(((storage.foldername(name))[2])::uuid)
         else false end);

alter publication supabase_realtime add table public.group_messages, public.group_members;

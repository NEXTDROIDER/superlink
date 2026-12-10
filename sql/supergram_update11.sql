-- Superlink, обновление 11: архив чатов. Запустить ОДИН раз в SQL Editor.
-- Архив личный: другие люди не видят, что вы убрали чат в архив.
-- Chat = id собеседника (личка) или id группы/канала.

create table public.chat_archive (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  chat       uuid not null,
  created_at timestamptz not null default now(),
  primary key (user_id, chat)
);
revoke all on public.chat_archive from anon, authenticated;
grant select, insert, delete on public.chat_archive to authenticated;
alter table public.chat_archive enable row level security;

create policy "archive: read own" on public.chat_archive
  for select to authenticated using (user_id = (select auth.uid()));
create policy "archive: add own" on public.chat_archive
  for insert to authenticated with check (user_id = (select auth.uid()));
create policy "archive: remove own" on public.chat_archive
  for delete to authenticated using (user_id = (select auth.uid()));

-- не больше 1000 чатов в архиве у одного человека
create function private.limit_archive() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  if (select count(*) from public.chat_archive where user_id = new.user_id) >= 1000 then
    raise exception 'too many archived';
  end if;
  return new;
end $$;
create trigger chat_archive_limit before insert on public.chat_archive
  for each row execute function private.limit_archive();

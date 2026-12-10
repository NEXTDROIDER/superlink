-- Superlink, обновление 2: ID, имя и аватарки. Запустить ОДИН раз в SQL Editor.

alter table public.profiles
  add column public_id    bigint generated always as identity (start with 100001) unique,
  add column display_name text check (char_length(display_name) between 1 and 40),
  add column avatar       text,
  add constraint avatar_in_own_folder
    check (avatar ~ ('^' || id::text || '/[0-9]+\.jpg$'));

-- Менять можно только ник, имя и аватарку; ID изменить нельзя
revoke insert, update on public.profiles from authenticated;
grant insert (id, username) on public.profiles to authenticated;
grant update (username, display_name, avatar) on public.profiles to authenticated;

create policy "profiles: edit own" on public.profiles
  for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- Хранилище аватарок: только JPEG до 1 МБ, каждый пишет только в свою папку
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 1048576, array['image/jpeg']);

create policy "avatars: upload own" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "avatars: see own" on storage.objects
  for select to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "avatars: delete own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

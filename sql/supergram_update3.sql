-- Superlink, обновление 3: фото и стикеры в чатах. Запустить ОДИН раз в SQL Editor.

alter table public.messages
  add column kind  text not null default 'text' check (kind in ('text', 'photo', 'sticker')),
  add column media text,
  add constraint media_matches_chat check (
    (kind = 'text' and media is null) or
    (kind <> 'text' and media is not null and
     media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(jpg|webp|png)$'))
  );

grant insert (kind, media) on public.messages to authenticated;

-- ЗАКРЫТОЕ хранилище: файл видят только отправитель и получатель
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('media', 'media', false, 2097152, array['image/jpeg', 'image/webp', 'image/png']);

create policy "media: send" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "media: only chat members" on storage.objects
  for select to authenticated
  using (bucket_id = 'media' and (select auth.uid())::text in
         ((storage.foldername(name))[1], (storage.foldername(name))[2]));

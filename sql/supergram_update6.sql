-- Superlink, обновление 6: голосовые сообщения. Запустить ОДИН раз в SQL Editor.

alter table public.messages
  drop constraint messages_kind_check,
  drop constraint media_matches_chat,
  add constraint messages_kind_check check (kind in ('text', 'photo', 'sticker', 'voice')),
  add constraint media_matches_chat check (
    (kind = 'text' and media is null) or
    (media is not null and (
      (kind in ('photo', 'sticker') and
       media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(jpg|webp|png)$')) or
      (kind = 'voice' and
       media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(webm|m4a|ogg)$'))
    ))
  );

alter table public.group_messages
  drop constraint group_messages_kind_check,
  drop constraint media_matches_group,
  add constraint group_messages_kind_check check (kind in ('text', 'photo', 'sticker', 'voice')),
  add constraint media_matches_group check (
    (kind = 'text' and media is null) or
    (media is not null and (
      (kind in ('photo', 'sticker') and
       media ~ ('^groups/' || group_id::text || '/' || sender::text || '/[0-9]+\.(jpg|webp|png)$')) or
      (kind = 'voice' and
       media ~ ('^groups/' || group_id::text || '/' || sender::text || '/[0-9]+\.(webm|m4a|ogg)$'))
    ))
  );

update storage.buckets
  set allowed_mime_types = array['image/jpeg', 'image/webp', 'image/png',
                                 'audio/webm', 'audio/mp4', 'audio/ogg']
  where id = 'media';

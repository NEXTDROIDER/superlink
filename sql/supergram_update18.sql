-- Superlink, обновление 18: доработка после работника (звонки и GIF-стикеры).
-- Запустить ОДИН раз в SQL Editor, ПОСЛЕ superlink_calls.sql (миграция от работника) и после update13.
--
-- 1) GIF-стикеры: без этого GIF не отправится (база принимала только jpg, webp, png).
-- 2) Звонки: защита таблицы call_signals. Без неё любой мог бы звонить заблокировавшему его человеку,
--    забаненный мог бы звонить, а таблицу можно было бы забить мусором.

-- ===== 1. GIF =====
alter table public.messages
  drop constraint media_matches_chat,
  add constraint media_matches_chat check (
    (kind in ('text', 'gift') and media is null) or
    (media is not null and (
      (kind in ('photo', 'sticker') and
       media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(jpg|webp|png|gif)$')) or
      (kind = 'voice' and
       media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(webm|m4a|ogg)$'))
    ))
  );

alter table public.group_messages
  drop constraint media_matches_group,
  add constraint media_matches_group check (
    (kind = 'text' and media is null) or
    (media is not null and (
      (kind in ('photo', 'sticker') and
       media ~ ('^groups/' || group_id::text || '/' || sender::text || '/[0-9]+\.(jpg|webp|png|gif)$')) or
      (kind = 'voice' and
       media ~ ('^groups/' || group_id::text || '/' || sender::text || '/[0-9]+\.(webm|m4a|ogg)$'))
    ))
  );

update storage.buckets
  set allowed_mime_types = array['image/jpeg', 'image/webp', 'image/png', 'image/gif',
                                 'audio/webm', 'audio/mp4', 'audio/ogg']
  where id = 'media';

-- ===== 2. Звонки =====
-- таблицу видят только участники звонка, менять и удалять сигналы клиент не может
revoke all on public.call_signals from anon, authenticated;
grant select, insert on public.call_signals to authenticated;
drop policy if exists "call participants can read signals" on public.call_signals;
drop policy if exists "sender can create call signals" on public.call_signals;
create policy "call participants can read signals" on public.call_signals for select to authenticated
  using ((select auth.uid()) in (sender, recipient));
create policy "sender can create call signals" on public.call_signals for insert to authenticated
  with check (sender = (select auth.uid()) and sender <> recipient);

-- сигнал не больше 16 КБ (обычный SDP занимает 2-8 КБ)
alter table public.call_signals add constraint call_payload_size check (octet_length(payload::text) <= 16000);
create index if not exists call_signals_created_idx on public.call_signals (created_at);

create function private.call_guard() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  if exists (select 1 from private.bans b where b.user_id = new.sender) then raise exception 'banned'; end if;
  if not exists (select 1 from public.profiles p where p.id = new.recipient) then raise exception 'not allowed'; end if;
  if exists (select 1 from public.blocks b
             where (b.blocker = new.recipient and b.blocked = new.sender)
                or (b.blocker = new.sender and b.blocked = new.recipient)) then
    raise exception 'blocked';
  end if;
  -- не больше 6 новых звонков в минуту и 200 сигналов в минуту
  if new.type = 'invite' and (select count(*) from public.call_signals s
       where s.sender = new.sender and s.type = 'invite' and s.created_at > now() - interval '1 minute') >= 6 then
    raise exception 'slow down';
  end if;
  if (select count(*) from public.call_signals s
       where s.sender = new.sender and s.created_at > now() - interval '1 minute') >= 200 then
    raise exception 'slow down';
  end if;
  -- старые сигналы нужны только на время звонка: чистим всё старше суток
  if new.type = 'invite' then
    delete from public.call_signals where created_at < now() - interval '1 day';
  end if;
  return new;
end $$;
revoke execute on function private.call_guard() from public, anon, authenticated;
create trigger call_signals_guard before insert on public.call_signals
  for each row execute function private.call_guard();

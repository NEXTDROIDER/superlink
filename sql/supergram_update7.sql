-- Superlink, обновление 7: удаление сообщений и огонёк (стрик). Запустить ОДИН раз в SQL Editor.

-- ===== Удалить можно только своё =====
grant delete on public.messages, public.group_messages to authenticated;

create policy "messages: delete own" on public.messages
  for delete to authenticated using (sender = (select auth.uid()));

create policy "group messages: delete own" on public.group_messages
  for delete to authenticated
  using (sender = (select auth.uid()) and private.is_member(group_id));

create policy "media: delete own" on storage.objects
  for delete to authenticated
  using (bucket_id = 'media' and (
    (storage.foldername(name))[1] = (select auth.uid())::text or
    ((storage.foldername(name))[1] = 'groups' and (storage.foldername(name))[3] = (select auth.uid())::text)
  ));

-- ===== Стрик: дни, когда писали ОБА (по киевскому времени) =====
-- Хранится отдельно, поэтому удаление сообщений стрик не сбрасывает
create table public.chat_days (
  a       uuid not null references public.profiles(id) on delete cascade,
  b       uuid not null references public.profiles(id) on delete cascade,
  day     date not null,
  a_wrote boolean not null default false,
  b_wrote boolean not null default false,
  primary key (a, b, day),
  check (a < b)
);
create index chat_days_b_idx on public.chat_days (b);
revoke all on public.chat_days from anon, authenticated;
alter table public.chat_days enable row level security;

create function private.mark_chat_day() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  if new.sender <> new.recipient then
    insert into public.chat_days as d (a, b, day, a_wrote, b_wrote)
    values (least(new.sender, new.recipient), greatest(new.sender, new.recipient),
            (new.created_at at time zone 'Europe/Kiev')::date,
            new.sender < new.recipient, new.sender > new.recipient)
    on conflict (a, b, day) do update
      set a_wrote = d.a_wrote or excluded.a_wrote,
          b_wrote = d.b_wrote or excluded.b_wrote;
  end if;
  return new;
end $$;

create trigger messages_chat_day after insert on public.messages
  for each row execute function private.mark_chat_day();

-- учитываем уже отправленные сообщения
insert into public.chat_days (a, b, day, a_wrote, b_wrote)
select least(sender, recipient), greatest(sender, recipient),
       (created_at at time zone 'Europe/Kiev')::date,
       bool_or(sender < recipient), bool_or(sender > recipient)
from public.messages
where sender <> recipient
group by 1, 2, 3;

-- мои стрики: с кем, сколько дней подряд и засчитан ли сегодняшний
create function public.streaks()
  returns table (friend uuid, days int, today boolean)
  language sql stable security definer set search_path = '' as
$$
  with mine as (
    select case when c.a = auth.uid() then c.b else c.a end as friend, c.day,
           c.day - (row_number() over (partition by c.a, c.b order by c.day))::int as run
    from public.chat_days c
    where auth.uid() in (c.a, c.b) and c.a_wrote and c.b_wrote
  ), runs as (
    select m.friend, count(*)::int as days, max(m.day) as last_day
    from mine m group by m.friend, m.run
  )
  select r.friend, r.days, r.last_day = (now() at time zone 'Europe/Kiev')::date
  from runs r
  where r.last_day >= (now() at time zone 'Europe/Kiev')::date - 1
$$;

revoke execute on function public.streaks() from public, anon;
grant execute on function public.streaks() to authenticated;

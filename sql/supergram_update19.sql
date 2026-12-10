-- Superlink, обновление 19: вкладка «Новости» (лента объявлений разработчика).
-- Запустить ОДИН раз в SQL Editor, ПОСЛЕ update16 (нужны private.is_owner и private.admin_log).
--
--   • читать новости может любой вошедший пользователь;
--   • писать, закреплять и удалять может только разработчик (owner), помощник — нет;
--   • заголовок до 100 символов, текст до 3000, в ленту выводятся последние 50 постов;
--   • публикации и удаления пишутся в журнал private.admin_log.

create table public.news (
  id         bigint generated always as identity primary key,
  title      text not null check (char_length(title) between 1 and 100),
  body       text not null check (char_length(body) between 1 and 3000),
  pinned     boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.news enable row level security;
revoke all on public.news from public, anon, authenticated;
grant select on public.news to authenticated;
create policy news_read on public.news for select to authenticated using (true);

create function public.post_news(t text, b text, pin boolean default false) returns public.news
  language plpgsql security definer set search_path = '' as
$$
declare n public.news;
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  t := trim(coalesce(t, '')); b := trim(coalesce(b, ''));
  if t = '' or b = '' or char_length(t) > 100 or char_length(b) > 3000 then raise exception 'bad news'; end if;
  insert into public.news (title, body, pinned) values (t, b, coalesce(pin, false)) returning * into n;
  insert into private.admin_log (admin, action, note) values (auth.uid(), 'news_post', left(t, 100));
  return n;
end $$;

create function public.news_set_pin(nid bigint, pin boolean) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  update public.news set pinned = coalesce(pin, false) where id = nid;
  insert into private.admin_log (admin, action, note) values (auth.uid(), case when pin then 'news_pin' else 'news_unpin' end, nid::text);
end $$;

create function public.delete_news(nid bigint) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  delete from public.news where id = nid;
  insert into private.admin_log (admin, action, note) values (auth.uid(), 'news_delete', nid::text);
end $$;

revoke execute on function public.post_news(text, text, boolean), public.news_set_pin(bigint, boolean), public.delete_news(bigint) from public, anon;
grant execute on function public.post_news(text, text, boolean), public.news_set_pin(bigint, boolean), public.delete_news(bigint) to authenticated;

-- Superlink, обновление 13: магазин молний (подарки, рамки, значки, темы).
-- Запустить ОДИН раз в SQL Editor, ПОСЛЕ Superlink_update12.sql.
--
-- Цены и права проверяет сервер. Приложение только показывает каталог и просит купить.
-- Подарки: тратят молнии отправителя и приходят в чат особым сообщением. Получатель молнии не получает,
-- поэтому через подарки нельзя перекачивать молнии между аккаунтами.
-- Рамки и значки: покупаются один раз, можно надеть одну рамку и один значок, их видят все.
-- Темы: покупаются один раз, у себя на телефоне.

-- ===== траты в истории молний =====
alter table public.wallet_log add column ref text;                         -- что куплено или подарено
alter table public.wallet_log drop constraint wallet_log_amount_check;
alter table public.wallet_log add constraint wallet_log_amount_check check (amount <> 0);
alter table public.wallet_log drop constraint wallet_log_reason_check;
alter table public.wallet_log add constraint wallet_log_reason_check
  check (reason in ('daily', 'daily_bonus', 'friend', 'friend_bonus', 'buy', 'gift'));
-- «одна награда за день» относится только к начислениям; покупок в день может быть сколько угодно
drop index public.wallet_log_once;
create unique index wallet_log_once on public.wallet_log
  (user_id, reason, day, coalesce(friend, '00000000-0000-0000-0000-000000000000'::uuid))
  where reason in ('daily', 'daily_bonus', 'friend', 'friend_bonus');

-- потратить молнии: false, если не хватает
create function private.spend(u uuid, amt int, why text, item text, fr uuid) returns boolean
  language plpgsql security definer set search_path = '' as
$$
begin
  update public.wallets set balance = balance - amt where user_id = u and balance >= amt;
  if not found then return false; end if;
  insert into public.wallet_log (user_id, amount, reason, friend, ref, day)
  values (u, -amt, why, fr, item, (now() at time zone 'Europe/Kiev')::date);
  return true;
end $$;
revoke execute on function private.spend(uuid, int, text, text, uuid) from public, anon, authenticated;

-- ===== каталог =====
create table public.shop (
  item   text primary key,
  kind   text not null check (kind in ('gift', 'frame', 'badge', 'theme')),
  title  text not null,
  emoji  text,
  price  int  not null check (price > 0),
  sort   int  not null default 0,
  active boolean not null default true
);
revoke all on public.shop from anon, authenticated;
grant select on public.shop to authenticated;
alter table public.shop enable row level security;
create policy "shop: read active" on public.shop for select to authenticated using (active);

insert into public.shop (item, kind, title, emoji, price, sort) values
  ('g_heart',   'gift',  'Сердечко', '❤️',  3, 1),
  ('g_rose',    'gift',  'Роза',     '🌹',  5, 2),
  ('g_bear',    'gift',  'Мишка',    '🧸', 10, 3),
  ('g_cake',    'gift',  'Торт',     '🎂', 15, 4),
  ('g_trophy',  'gift',  'Кубок',    '🏆', 25, 5),
  ('g_diamond', 'gift',  'Алмаз',    '💎', 50, 6),
  ('f_gold',    'frame', 'Золото',   null, 25, 1),
  ('f_neon',    'frame', 'Неон',     null, 30, 2),
  ('f_fire',    'frame', 'Огонь',    null, 40, 3),
  ('b_bolt',    'badge', 'Молния',   '⚡', 10, 1),
  ('b_fire',    'badge', 'Огонёк',   '🔥', 15, 2),
  ('b_star',    'badge', 'Звезда',   '⭐', 20, 3),
  ('b_crown',   'badge', 'Корона',   '👑', 50, 4),
  ('t_sunset',  'theme', 'Закат',    null, 40, 1),
  ('t_ocean',   'theme', 'Океан',    null, 40, 2),
  ('t_sakura',  'theme', 'Сакура',   null, 40, 3);

-- ===== покупки =====
create table public.purchases (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  item       text not null references public.shop(item),
  created_at timestamptz not null default now(),
  primary key (user_id, item)
);
revoke all on public.purchases from anon, authenticated;
grant select on public.purchases to authenticated;
alter table public.purchases enable row level security;
create policy "purchases: read own" on public.purchases
  for select to authenticated using (user_id = (select auth.uid()));

-- что надето: видят все (как ник и аватарка), менять можно только через функцию equip_item
alter table public.profiles add column frame text, add column badge text;

create function public.buy_item(it text) returns int
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); s public.shop;
begin
  if me is null then raise exception 'not signed in'; end if;
  select * into s from public.shop x where x.item = it and x.active and x.kind in ('frame', 'badge', 'theme');
  if not found then raise exception 'not allowed'; end if;
  if exists (select 1 from public.purchases p where p.user_id = me and p.item = it) then
    raise exception 'already owned';
  end if;
  if not private.spend(me, s.price, 'buy', it, null) then raise exception 'not enough bolts'; end if;
  insert into public.purchases (user_id, item) values (me, it);
  return (select w.balance from public.wallets w where w.user_id = me);
end $$;

create function public.equip_item(slot text, it text) returns void
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid();
begin
  if me is null or slot not in ('frame', 'badge') then raise exception 'not allowed'; end if;
  if it is not null and not exists (
       select 1 from public.purchases p join public.shop s on s.item = p.item
       where p.user_id = me and p.item = it and s.kind = slot) then
    raise exception 'not allowed';
  end if;
  if slot = 'frame' then update public.profiles set frame = it where id = me;
  else update public.profiles set badge = it where id = me; end if;
end $$;

-- ===== подарки =====
alter table public.messages
  drop constraint messages_kind_check,
  drop constraint media_matches_chat,
  add constraint messages_kind_check check (kind in ('text', 'photo', 'sticker', 'voice', 'gift')),
  add constraint media_matches_chat check (
    (kind in ('text', 'gift') and media is null) or
    (media is not null and (
      (kind in ('photo', 'sticker') and
       media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(jpg|webp|png)$')) or
      (kind = 'voice' and
       media ~ ('^' || sender::text || '/' || recipient::text || '/[0-9]+\.(webm|m4a|ogg)$'))
    ))
  );

-- сообщение-подарок можно создать только через send_gift: напрямую из приложения нельзя
-- (триггер без security definer: current_user здесь тот, кто выполняет вставку)
create function private.guard_gift() returns trigger
  language plpgsql set search_path = '' as
$$
begin
  if new.kind = 'gift' and current_user in ('anon', 'authenticated') then
    raise exception 'not allowed';
  end if;
  return new;
end $$;
create trigger messages_guard_gift before insert on public.messages
  for each row execute function private.guard_gift();

create function public.send_gift(to_user uuid, gift text) returns public.messages
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); s public.shop; m public.messages;
begin
  if me is null or to_user = me or not exists (select 1 from public.profiles where id = to_user) then
    raise exception 'not allowed';
  end if;
  select * into s from public.shop x where x.item = gift and x.active and x.kind = 'gift';
  if not found then raise exception 'not allowed'; end if;
  if exists (select 1 from public.blocks b where b.blocker = to_user and b.blocked = me) then
    raise exception 'blocked';
  end if;
  if not private.spend(me, s.price, 'gift', gift, to_user) then raise exception 'not enough bolts'; end if;
  insert into public.messages (sender, recipient, body, kind)
  values (me, to_user, s.emoji || ' Подарок: ' || s.title, 'gift')
  returning * into m;
  return m;
end $$;

revoke execute on function public.buy_item(text), public.equip_item(text, text),
  public.send_gift(uuid, text) from public, anon;
grant execute on function public.buy_item(text), public.equip_item(text, text),
  public.send_gift(uuid, text) to authenticated;

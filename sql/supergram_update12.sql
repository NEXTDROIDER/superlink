-- Superlink, обновление 12: молнии ⚡ (внутренняя валюта). Запустить ОДИН раз в SQL Editor.
--
-- Как зарабатываются молнии (всё считает сервер, из приложения баланс изменить нельзя):
--   * вход в приложение: +1 ⚡ раз в сутки; на каждый 7-й день подряд ещё +4 ⚡ (итого 5);
--   * огонёк с другом: когда вы оба написали друг другу за день, каждому +1 ⚡;
--     на каждый 7-й день огонька с этим другом ещё +4 ⚡;
--     не больше 3 ⚡ в сутки за огоньки (кроме бонусов за 7-й день), чтобы не накручивали.
-- Сутки считаются по киевскому времени, как и огонёк.
-- Молнии нельзя купить за деньги и нельзя вывести: это только игровые очки.

create table public.wallets (
  user_id      uuid primary key references public.profiles(id) on delete cascade,
  balance      int  not null default 0 check (balance >= 0),
  login_streak int  not null default 0,
  last_login   date
);
create table public.wallet_log (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  amount     int  not null check (amount > 0),
  reason     text not null check (reason in ('daily', 'daily_bonus', 'friend', 'friend_bonus')),
  friend     uuid,                       -- с кем огонёк (без внешнего ключа: запись останется, если друг уйдёт)
  day        date not null,
  created_at timestamptz not null default now()
);
create index wallet_log_user_idx on public.wallet_log (user_id, id desc);
-- одна награда одного вида за день (и за одного друга)
create unique index wallet_log_once on public.wallet_log
  (user_id, reason, day, coalesce(friend, '00000000-0000-0000-0000-000000000000'::uuid));

revoke all on public.wallets, public.wallet_log from anon, authenticated;
grant select on public.wallets, public.wallet_log to authenticated;
alter table public.wallets enable row level security;
alter table public.wallet_log enable row level security;
create policy "wallets: read own" on public.wallets
  for select to authenticated using (user_id = (select auth.uid()));
create policy "wallet log: read own" on public.wallet_log
  for select to authenticated using (user_id = (select auth.uid()));

-- начислить: true, если награда новая (повторная за тот же день не засчитывается)
create function private.award(u uuid, amt int, why text, fr uuid, d date) returns boolean
  language plpgsql security definer set search_path = '' as
$$
begin
  insert into public.wallet_log (user_id, amount, reason, friend, day) values (u, amt, why, fr, d)
  on conflict do nothing;
  if not found then return false; end if;
  insert into public.wallets as w (user_id, balance) values (u, amt)
  on conflict (user_id) do update set balance = w.balance + amt;
  return true;
end $$;
revoke execute on function private.award(uuid, int, text, uuid, date) from public, anon, authenticated;

-- ежедневный вход
create function public.claim_daily()
  returns table (earned int, balance int, streak int, claimed boolean)
  language plpgsql security definer set search_path = '' as
$$
declare
  me uuid := auth.uid();
  today date := (now() at time zone 'Europe/Kiev')::date;
  w public.wallets; s int; got int := 0;
begin
  if me is null then raise exception 'not signed in'; end if;
  insert into public.wallets (user_id) values (me) on conflict do nothing;
  select * into w from public.wallets x where x.user_id = me for update;
  if w.last_login = today then
    return query select 0, w.balance, w.login_streak, false;
    return;
  end if;
  s := case when w.last_login = today - 1 then w.login_streak + 1 else 1 end;
  update public.wallets x set login_streak = s, last_login = today where x.user_id = me;
  if private.award(me, 1, 'daily', null, today) then got := 1; end if;
  if s % 7 = 0 and private.award(me, 4, 'daily_bonus', null, today) then got := got + 4; end if;
  return query select got, (select x.balance from public.wallets x where x.user_id = me), s, true;
end $$;
revoke execute on function public.claim_daily() from public, anon;
grant execute on function public.claim_daily() to authenticated;

-- огонёк с другом: день засчитан, когда написали оба
create function private.award_friend_day() returns trigger
  language plpgsql security definer set search_path = '' as
$$
declare uid uuid; fr uuid; run int;
begin
  if not (new.a_wrote and new.b_wrote) or (tg_op = 'UPDATE' and old.a_wrote and old.b_wrote) then
    return null;
  end if;
  -- сколько дней подряд длится огонёк, считая этот день
  with t as (
    select c.day, c.day - (row_number() over (order by c.day))::int as g
    from public.chat_days c
    where c.a = new.a and c.b = new.b and c.a_wrote and c.b_wrote and c.day <= new.day
  )
  select count(*)::int into run from t where t.g = (select t2.g from t t2 where t2.day = new.day);
  foreach uid in array array[new.a, new.b] loop
    fr := case when uid = new.a then new.b else new.a end;
    if (select count(*) from public.wallet_log l
        where l.user_id = uid and l.day = new.day and l.reason = 'friend') < 3 then
      if private.award(uid, 1, 'friend', fr, new.day) and run % 7 = 0 then
        perform private.award(uid, 4, 'friend_bonus', fr, new.day);
      end if;
    end if;
  end loop;
  return null;
exception when others then
  return null;   -- сбой награды не должен мешать отправке сообщений
end $$;

create trigger chat_days_award after insert or update on public.chat_days
  for each row execute function private.award_friend_day();

-- Superlink, обновление 16: «правая рука разработчика» (роль помощника).
-- Запустить ОДИН раз в SQL Editor, ПОСЛЕ update15.
--
-- Помощник может: смотреть сводку и жалобы, искать людей, банить и разбанивать (кроме разработчика и других помощников).
-- Помощник НЕ может: выдавать молнии, менять цены и товары магазина, назначать и снимать помощников.
-- Назначает помощника только разработчик (аккаунт ID 100001) из приложения: Меню разработчика → Люди.
-- Все баны, разбаны и назначения пишутся в журнал private.admin_log (видно в SQL Editor).

alter table private.admins add column role text not null default 'owner' check (role in ('owner', 'helper'));

create table private.admin_log (
  id     bigint generated always as identity primary key,
  admin  uuid not null,
  action text not null,
  target uuid,
  note   text,
  at     timestamptz not null default now()
);
revoke all on private.admin_log from public, anon, authenticated;
alter table private.admin_log enable row level security;

create function private.is_owner() returns boolean
  language sql stable security definer set search_path = '' as
$$ select exists (select 1 from private.admins where user_id = (select auth.uid()) and role = 'owner') $$;
revoke execute on function private.is_owner() from public, anon, authenticated;

-- приложение спрашивает свою роль: owner, helper или пусто
create function public.my_admin_role() returns text
  language sql stable security definer set search_path = '' as
$$ select role from private.admins where user_id = (select auth.uid()) $$;
revoke execute on function public.my_admin_role() from public, anon;
grant execute on function public.my_admin_role() to authenticated;

-- поиск людей: теперь ещё показывает роль
drop function public.admin_find_user(text);
create function public.admin_find_user(q text)
  returns table (id uuid, public_id bigint, username text, display_name text, created_at timestamptz,
                 balance int, banned boolean, reports_against int, role text)
  language plpgsql stable security definer set search_path = '' as
$$
declare s text := lower(trim(coalesce(q, '')));
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  if char_length(s) < 1 then return; end if;
  return query
    select p.id, p.public_id, p.username, p.display_name, p.created_at,
           coalesce(w.balance, 0),
           exists (select 1 from private.bans b where b.user_id = p.id),
           (select count(*)::int from public.reports r where r.target = p.id),
           (select a.role from private.admins a where a.user_id = p.id)
    from public.profiles p
    left join public.wallets w on w.user_id = p.id
    where p.public_id::text = s
       or strpos(p.username, s) > 0
       or strpos(lower(coalesce(p.display_name, '')), s) > 0
    order by (p.public_id::text = s) desc, p.public_id
    limit 20;
end $$;
revoke execute on function public.admin_find_user(text) from public, anon;
grant execute on function public.admin_find_user(text) to authenticated;

-- назначить или снять помощника: только разработчик
create function public.admin_set_helper(u uuid, on_ boolean) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  if u = auth.uid() or not exists (select 1 from public.profiles p where p.id = u)
     or exists (select 1 from private.admins a where a.user_id = u and a.role = 'owner') then
    raise exception 'not allowed';
  end if;
  if on_ is null then raise exception 'not allowed'; end if;
  if on_ then
    if exists (select 1 from private.bans b where b.user_id = u) then raise exception 'not allowed'; end if;
    insert into private.admins (user_id, role) values (u, 'helper') on conflict (user_id) do nothing;
  else
    delete from private.admins where user_id = u and role = 'helper';
  end if;
  insert into private.admin_log (admin, action, target) values (auth.uid(), case when on_ then 'helper_on' else 'helper_off' end, u);
end $$;
revoke execute on function public.admin_set_helper(uuid, boolean) from public, anon;
grant execute on function public.admin_set_helper(uuid, boolean) to authenticated;

-- баны теперь пишутся в журнал
create or replace function public.admin_ban(u uuid, why text default null) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  if u = auth.uid() or exists (select 1 from private.admins a where a.user_id = u)
     or not exists (select 1 from public.profiles p where p.id = u) then
    raise exception 'not allowed';
  end if;
  insert into private.bans (user_id, reason) values (u, nullif(trim(coalesce(why, '')), ''))
    on conflict (user_id) do update set reason = excluded.reason, at = now();
  update auth.users set banned_until = now() + interval '100 years' where id = u;
  begin
    delete from auth.sessions where user_id = u;
  exception when others then null;
  end;
  insert into private.admin_log (admin, action, target, note) values (auth.uid(), 'ban', u, nullif(trim(coalesce(why, '')), ''));
end $$;

create or replace function public.admin_unban(u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  delete from private.bans where user_id = u;
  update auth.users set banned_until = null where id = u;
  insert into private.admin_log (admin, action, target) values (auth.uid(), 'unban', u);
end $$;

-- молнии и магазин: только разработчик
create or replace function public.admin_grant(amt int) returns int
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); nb int;
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  if amt is null or amt = 0 or amt not between -1000 and 1000 then raise exception 'not allowed'; end if;
  insert into public.wallets as w (user_id, balance) values (me, 0) on conflict do nothing;
  update public.wallets set balance = balance + amt where user_id = me and balance + amt >= 0
    returning balance into nb;
  if not found then raise exception 'not enough bolts'; end if;
  insert into public.wallet_log (user_id, amount, reason, ref, day)
  values (me, amt, 'admin', 'dev', (now() at time zone 'Europe/Kiev')::date);
  return nb;
end $$;

create or replace function public.admin_shop() returns setof public.shop
  language plpgsql stable security definer set search_path = '' as
$$
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  return query select * from public.shop s order by s.kind, s.sort, s.item;
end $$;

create or replace function public.admin_shop_set(it text, new_price int, is_active boolean) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_owner() then raise exception 'not allowed'; end if;
  if new_price is null or new_price not between 1 and 100000 or is_active is null then raise exception 'not allowed'; end if;
  update public.shop set price = new_price, active = is_active where item = it;
  if not found then raise exception 'not allowed'; end if;
end $$;

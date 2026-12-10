-- Superlink, обновление 15: меню разработчика. Запустить ОДИН раз в SQL Editor,
-- ПОСЛЕ update9 (жалобы), update12 и update13 (молнии и магазин).
--
-- Кто разработчик: аккаунт с ID 100001. Проверяет СЕРВЕР: у всех остальных любая из функций
-- admin_* отвечает «not allowed», даже если взломать приложение на телефоне.
-- Чужие молнии выдавать нельзя: admin_grant меняет баланс только самому разработчику.

-- ===== кто разработчик =====
create table private.admins (
  user_id uuid primary key references public.profiles(id) on delete cascade
);
revoke all on private.admins from public, anon, authenticated;
alter table private.admins enable row level security;
insert into private.admins (user_id) select id from public.profiles where public_id = 100001;

create function private.is_admin() returns boolean
  language sql stable security definer set search_path = '' as
$$ select exists (select 1 from private.admins where user_id = (select auth.uid())) $$;
revoke execute on function private.is_admin() from public, anon, authenticated;

-- приложение спрашивает, показывать ли меню; для всех остальных ответ false
create function public.am_i_admin() returns boolean
  language sql stable security definer set search_path = '' as
$$ select private.is_admin() $$;
revoke execute on function public.am_i_admin() from public, anon;
grant execute on function public.am_i_admin() to authenticated;

-- ===== баны =====
create table private.bans (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  reason  text,
  at      timestamptz not null default now()
);
revoke all on private.bans from public, anon, authenticated;
alter table private.bans enable row level security;

-- забаненный не может писать ни в личке, ни в группах и каналах (действует сразу)
create function private.reject_banned() returns trigger
  language plpgsql security definer set search_path = '' as
$$
begin
  if exists (select 1 from private.bans b where b.user_id = new.sender) then
    raise exception 'banned';
  end if;
  return new;
end $$;
create trigger messages_banned before insert on public.messages
  for each row execute function private.reject_banned();
create trigger group_messages_banned before insert on public.group_messages
  for each row execute function private.reject_banned();

-- ===== статистика =====
create function public.admin_stats() returns jsonb
  language plpgsql stable security definer set search_path = '' as
$$
declare today date := (now() at time zone 'Europe/Kiev')::date; day_start timestamptz;
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  day_start := today::timestamp at time zone 'Europe/Kiev';
  return jsonb_build_object(
    'users',        (select count(*) from public.profiles),
    'new_today',    (select count(*) from public.profiles where created_at >= day_start),
    'active_today', (select count(*) from public.wallets where last_login = today),
    'messages',     (select count(*) from public.messages),
    'messages_today', (select count(*) from public.messages where created_at >= day_start)
                    + (select count(*) from public.group_messages where created_at >= day_start),
    'group_messages', (select count(*) from public.group_messages),
    'groups',       (select count(*) from public.groups where not is_channel),
    'channels',     (select count(*) from public.groups where is_channel),
    'reports_open', (select count(*) from public.reports where status <> 'done'),
    'banned',       (select count(*) from private.bans),
    'bolts_total',  (select coalesce(sum(balance), 0) from public.wallets));
end $$;

-- ===== жалобы =====
create function public.admin_reports(only_open boolean default true)
  returns table (id bigint, reporter_name text, target uuid, target_name text, reason text, details text,
                 in_group uuid, message_body text, message_kind text, status text, created_at timestamptz,
                 target_banned boolean)
  language plpgsql stable security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  return query
    select r.id, rp.username, r.target, coalesce(r.target_username, tp.username), r.reason, r.details,
           r.in_group, r.message_body, r.message_kind, r.status, r.created_at,
           exists (select 1 from private.bans b where b.user_id = r.target)
    from public.reports r
    left join public.profiles rp on rp.id = r.reporter
    left join public.profiles tp on tp.id = r.target
    where (not only_open or r.status <> 'done')
    order by r.id desc limit 50;
end $$;

create function public.admin_report_set(rid bigint, st text) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  if st not in ('seen', 'done') then raise exception 'not allowed'; end if;
  update public.reports set status = st where id = rid;
end $$;

-- ===== люди =====
create function public.admin_find_user(q text)
  returns table (id uuid, public_id bigint, username text, display_name text, created_at timestamptz,
                 balance int, banned boolean, reports_against int)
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
           (select count(*)::int from public.reports r where r.target = p.id)
    from public.profiles p
    left join public.wallets w on w.user_id = p.id
    where p.public_id::text = s
       or strpos(p.username, s) > 0
       or strpos(lower(coalesce(p.display_name, '')), s) > 0
    order by (p.public_id::text = s) desc, p.public_id
    limit 20;
end $$;

-- бан: писать нельзя сразу, войти заново нельзя (вход закрывает сам Supabase Auth)
create function public.admin_ban(u uuid, why text default null) returns void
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
    delete from auth.sessions where user_id = u;   -- выйти на всех устройствах
  exception when others then null;
  end;
end $$;

create function public.admin_unban(u uuid) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  delete from private.bans where user_id = u;
  update auth.users set banned_until = null where id = u;
end $$;

-- ===== молнии: только себе =====
alter table public.wallet_log drop constraint wallet_log_reason_check;
alter table public.wallet_log add constraint wallet_log_reason_check
  check (reason in ('daily', 'daily_bonus', 'friend', 'friend_bonus', 'buy', 'gift', 'admin'));

create function public.admin_grant(amt int) returns int
  language plpgsql security definer set search_path = '' as
$$
declare me uuid := auth.uid(); nb int;
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  if amt is null or amt = 0 or amt not between -1000 and 1000 then raise exception 'not allowed'; end if;
  insert into public.wallets as w (user_id, balance) values (me, 0) on conflict do nothing;
  update public.wallets set balance = balance + amt where user_id = me and balance + amt >= 0
    returning balance into nb;
  if not found then raise exception 'not enough bolts'; end if;
  insert into public.wallet_log (user_id, amount, reason, ref, day)
  values (me, amt, 'admin', 'dev', (now() at time zone 'Europe/Kiev')::date);
  return nb;
end $$;

-- ===== магазин =====
create function public.admin_shop() returns setof public.shop
  language plpgsql stable security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  return query select * from public.shop s order by s.kind, s.sort, s.item;
end $$;

create function public.admin_shop_set(it text, new_price int, is_active boolean) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if not private.is_admin() then raise exception 'not allowed'; end if;
  if new_price is null or new_price not between 1 and 100000 or is_active is null then raise exception 'not allowed'; end if;
  update public.shop set price = new_price, active = is_active where item = it;
  if not found then raise exception 'not allowed'; end if;
end $$;

revoke execute on function public.admin_stats(), public.admin_reports(boolean),
  public.admin_report_set(bigint, text), public.admin_find_user(text),
  public.admin_ban(uuid, text), public.admin_unban(uuid), public.admin_grant(int),
  public.admin_shop(), public.admin_shop_set(text, int, boolean) from public, anon;
grant execute on function public.admin_stats(), public.admin_reports(boolean),
  public.admin_report_set(bigint, text), public.admin_find_user(text),
  public.admin_ban(uuid, text), public.admin_unban(uuid), public.admin_grant(int),
  public.admin_shop(), public.admin_shop_set(text, int, boolean) to authenticated;

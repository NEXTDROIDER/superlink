-- Superlink, обновление 17: передать молнии другому человеку.
-- Запустить ОДИН раз в SQL Editor, ПОСЛЕ update13 (лучше после 15 и 16).
--
-- Правила проверяет сервер:
--   • от 1 до 100 ⚡ за один раз, не больше 100 ⚡ в сутки (по киевскому времени);
--   • отправлять могут аккаунты старше суток (чтобы нельзя было гонять молнии между свежими «двойниками»);
--   • себе передать нельзя, тому, кто вас заблокировал, нельзя, забаненный не может;
--   • получатель видит перевод в чате, обе стороны видят запись в истории молний;
--   • перевод нельзя отменить.

alter table public.wallet_log drop constraint wallet_log_reason_check;
alter table public.wallet_log add constraint wallet_log_reason_check
  check (reason in ('daily', 'daily_bonus', 'friend', 'friend_bonus', 'buy', 'gift', 'admin', 'xfer_out', 'xfer_in'));

create function public.send_bolts(to_user uuid, amt int) returns public.messages
  language plpgsql security definer set search_path = '' as
$$
declare
  me uuid := auth.uid(); today date := (now() at time zone 'Europe/Kiev')::date;
  bal int; sent_today int; m public.messages;
begin
  if me is null or to_user is null or to_user = me or amt is null or amt not between 1 and 100
     or not exists (select 1 from public.profiles p where p.id = to_user) then
    raise exception 'not allowed';
  end if;
  if (select p.created_at from public.profiles p where p.id = me) > now() - interval '1 day' then
    raise exception 'too new';
  end if;
  if exists (select 1 from public.blocks b where b.blocker = to_user and b.blocked = me) then
    raise exception 'blocked';
  end if;
  if exists (select 1 from private.bans b where b.user_id = me) then raise exception 'banned'; end if;

  -- замок на кошелёк отправителя: два одновременных перевода не обойдут лимит
  select w.balance into bal from public.wallets w where w.user_id = me for update;
  if bal is null or bal < amt then raise exception 'not enough bolts'; end if;
  select coalesce(-sum(l.amount), 0) into sent_today
    from public.wallet_log l where l.user_id = me and l.reason = 'xfer_out' and l.day = today;
  if sent_today + amt > 100 then raise exception 'daily limit'; end if;

  update public.wallets set balance = balance - amt where user_id = me;
  insert into public.wallets as w (user_id, balance) values (to_user, amt)
    on conflict (user_id) do update set balance = w.balance + amt;
  insert into public.wallet_log (user_id, amount, reason, friend, day) values (me, -amt, 'xfer_out', to_user, today);
  insert into public.wallet_log (user_id, amount, reason, friend, day) values (to_user, amt, 'xfer_in', me, today);

  insert into public.messages (sender, recipient, body, kind)
  values (me, to_user, '⚡ Молнии: ' || amt, 'gift')
  returning * into m;
  return m;
end $$;

revoke execute on function public.send_bolts(uuid, int) from public, anon;
grant execute on function public.send_bolts(uuid, int) to authenticated;

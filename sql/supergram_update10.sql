-- Superlink, обновление 10: удаление аккаунта. Запустить ОДИН раз в SQL Editor.
--
-- Что удаляется вместе с аккаунтом (всё каскадом, через auth.users -> profiles):
--   профиль, личные сообщения (в обе стороны), сообщения в группах, реакции, участие в группах,
--   блокировки, настройки уведомлений, серии дней (огонь).
--   Группы и каналы, где человек владелец, удаляются целиком.
--   Жалобы, которые человек подавал, удаляются; жалобы НА него остаются для модерации без привязки к профилю.
-- Файлы в Storage приложение удаляет само перед вызовом этой функции:
-- из SQL их удалить нельзя, Supabase запрещает прямое удаление из storage.objects.

create function public.delete_my_account() returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  delete from auth.users where id = auth.uid();
end $$;

revoke execute on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

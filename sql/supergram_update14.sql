-- Superlink, обновление 14: новое название в уведомлениях. Запустить ОДИН раз в SQL Editor.
create or replace function private.push(topic text, message text, priority int) returns void
  language plpgsql security definer set search_path = '' as
$$
begin
  perform net.http_post(
    url  := 'https://ntfy.sh/',
    body := jsonb_build_object('topic', topic, 'title', 'Superlink', 'message', message, 'priority', priority));
end $$;

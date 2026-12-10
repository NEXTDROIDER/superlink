-- Superlink, update 21: backend reliability and messaging primitives.
-- Apply once in Supabase SQL Editor after update20 and superlink_calls.sql.
-- Backwards-compatible: adds tables/RPCs and indexes; does not rewrite existing messages.

-- ===== 1. Presence =====
create table if not exists public.user_presence (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  status text not null default 'online' check (status in ('online', 'away', 'busy')),
  last_seen timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists user_presence_last_seen_idx
  on public.user_presence (last_seen desc);

alter table public.user_presence enable row level security;
revoke all on public.user_presence from public, anon, authenticated;
grant select on public.user_presence to authenticated;
drop policy if exists "presence: authenticated read" on public.user_presence;
create policy "presence: authenticated read" on public.user_presence
  for select to authenticated using (auth.uid() is not null);

create or replace function public.set_my_presence(new_status text default 'online')
returns public.user_presence
language plpgsql
security definer
set search_path = ''
as $$
declare result public.user_presence;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if new_status not in ('online', 'away', 'busy') then raise exception 'invalid status'; end if;

  insert into public.user_presence (user_id, status, last_seen, updated_at)
  values (auth.uid(), new_status, now(), now())
  on conflict (user_id) do update
    set status = excluded.status, last_seen = now(), updated_at = now()
  returning * into result;
  return result;
end
$$;

create or replace function public.touch_my_presence()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  insert into public.user_presence (user_id, status, last_seen, updated_at)
  values (auth.uid(), 'online', now(), now())
  on conflict (user_id) do update
    set last_seen = now(), updated_at = now();
end
$$;

-- ===== 2. Message reactions =====
create table if not exists public.message_reactions (
  message_id bigint not null references public.messages(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  reaction text not null check (reaction in ('👍', '❤️', '😂', '😮', '😢', '🔥', '👏', '🎉')),
  created_at timestamptz not null default now(),
  primary key (message_id, user_id)
);
create index if not exists message_reactions_message_idx
  on public.message_reactions (message_id, created_at);

alter table public.message_reactions enable row level security;
revoke all on public.message_reactions from public, anon, authenticated;
grant select on public.message_reactions to authenticated;
drop policy if exists "message reactions: conversation participants read" on public.message_reactions;
create policy "message reactions: conversation participants read" on public.message_reactions
  for select to authenticated
  using (
    exists (
      select 1 from public.messages m
      where m.id = message_id
        and (m.sender = auth.uid() or m.recipient = auth.uid())
    )
  );

create or replace function public.toggle_message_reaction(p_message_id bigint, p_reaction text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare me uuid := auth.uid(); current_reaction text;
begin
  if me is null then raise exception 'not signed in'; end if;
  if p_reaction not in ('👍', '❤️', '😂', '😮', '😢', '🔥', '👏', '🎉') then
    raise exception 'invalid reaction';
  end if;

  perform 1 from public.messages m
    where m.id = p_message_id
      and (m.sender = me or m.recipient = me)
      and not exists (
        select 1 from public.blocks b
        where (b.blocker = m.sender and b.blocked = m.recipient)
           or (b.blocker = m.recipient and b.blocked = m.sender)
      );
  if not found then raise exception 'message unavailable'; end if;

  select r.reaction into current_reaction
    from public.message_reactions r
    where r.message_id = p_message_id and r.user_id = me
    for update;

  if current_reaction = p_reaction then
    delete from public.message_reactions
      where message_id = p_message_id and user_id = me;
    return false;
  end if;

  insert into public.message_reactions (message_id, user_id, reaction)
    values (p_message_id, me, p_reaction)
    on conflict (message_id, user_id)
    do update set reaction = excluded.reaction, created_at = now();
  return true;
end
$$;

-- ===== 3. Read receipts =====
create table if not exists public.message_reads (
  message_id bigint not null references public.messages(id) on delete cascade,
  reader uuid not null references public.profiles(id) on delete cascade,
  read_at timestamptz not null default now(),
  primary key (message_id, reader)
);
create index if not exists message_reads_reader_idx
  on public.message_reads (reader, read_at desc);

alter table public.message_reads enable row level security;
revoke all on public.message_reads from public, anon, authenticated;
grant select on public.message_reads to authenticated;
drop policy if exists "message reads: conversation participants read" on public.message_reads;
create policy "message reads: conversation participants read" on public.message_reads
  for select to authenticated
  using (
    reader = auth.uid()
    or exists (
      select 1 from public.messages m
      where m.id = message_id and m.sender = auth.uid()
    )
  );

create or replace function public.mark_chat_read(p_peer uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare me uuid := auth.uid(); affected integer;
begin
  if me is null or p_peer is null or p_peer = me then
    raise exception 'invalid conversation';
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_peer) then
    raise exception 'conversation unavailable';
  end if;
  if exists (
    select 1 from public.blocks b
    where (b.blocker = me and b.blocked = p_peer)
       or (b.blocker = p_peer and b.blocked = me)
  ) then
    raise exception 'conversation unavailable';
  end if;

  insert into public.message_reads (message_id, reader, read_at)
  select m.id, me, now()
  from public.messages m
  where m.sender = p_peer and m.recipient = me
    and not exists (
      select 1 from public.message_reads mr
      where mr.message_id = m.id and mr.reader = me
    )
  order by m.id desc
  limit 500
  on conflict (message_id, reader) do nothing;

  get diagnostics affected = row_count;
  return affected;
end
$$;

-- ===== 4. Message rate protection =====
-- A per-sender rolling limit reduces accidental loops and basic spam.
create or replace function private.superlink_message_rate_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare recent_count integer;
begin
  if new.sender is distinct from auth.uid() then
    raise exception 'invalid sender';
  end if;
  select count(*)::integer into recent_count
  from public.messages m
  where m.sender = new.sender
    and m.created_at > now() - interval '30 seconds';

  if recent_count >= 30 then
    raise exception 'rate limit: wait before sending more messages';
  end if;
  return new;
end
$$;

revoke execute on function private.superlink_message_rate_guard() from public, anon, authenticated;
drop trigger if exists messages_superlink_rate_guard on public.messages;
create trigger messages_superlink_rate_guard
before insert on public.messages
for each row execute function private.superlink_message_rate_guard();

-- ===== 5. Query performance =====
create index if not exists messages_conversation_order_idx
  on public.messages (sender, recipient, id desc);
create index if not exists messages_unread_lookup_idx
  on public.messages (recipient, sender, id desc);

-- ===== 6. RPC permissions =====
revoke execute on function public.set_my_presence(text) from public, anon;
revoke execute on function public.touch_my_presence() from public, anon;
revoke execute on function public.toggle_message_reaction(bigint, text) from public, anon;
revoke execute on function public.mark_chat_read(uuid) from public, anon;
grant execute on function public.set_my_presence(text) to authenticated;
grant execute on function public.touch_my_presence() to authenticated;
grant execute on function public.toggle_message_reaction(bigint, text) to authenticated;
grant execute on function public.mark_chat_read(uuid) to authenticated;

-- Realtime can be enabled from Supabase Dashboard if the project publication
-- does not automatically include newly created tables.
do $$
begin
  alter publication supabase_realtime add table public.user_presence;
exception when duplicate_object then null;
when undefined_object then null;
end
$$;
do $$
begin
  alter publication supabase_realtime add table public.message_reactions;
exception when duplicate_object then null;
when undefined_object then null;
end
$$;
do $$
begin
  alter publication supabase_realtime add table public.message_reads;
exception when duplicate_object then null;
when undefined_object then null;
end
$$;

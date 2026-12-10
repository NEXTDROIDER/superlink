-- Superlink, версия 1. Вставьте целиком в Supabase -> SQL Editor и нажмите Run.

create table public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  username   text not null unique check (username ~ '^[a-z0-9_]{3,20}$'),
  created_at timestamptz not null default now()
);

create table public.messages (
  id         bigint generated always as identity primary key,
  sender     uuid not null references public.profiles(id) on delete cascade,
  recipient  uuid not null references public.profiles(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 4000),
  created_at timestamptz not null default now()
);

create index messages_sender_idx    on public.messages (sender, id);
create index messages_recipient_idx on public.messages (recipient, id);

-- Права: без входа в аккаунт не доступно ничего
revoke all on public.profiles, public.messages from anon, authenticated;
grant select, insert on public.profiles to authenticated;
grant select on public.messages to authenticated;
grant insert (sender, recipient, body) on public.messages to authenticated;

alter table public.profiles enable row level security;
alter table public.messages enable row level security;

create policy "profiles: read" on public.profiles
  for select to authenticated using (true);

create policy "profiles: create own" on public.profiles
  for insert to authenticated with check (id = (select auth.uid()));

create policy "messages: read own" on public.messages
  for select to authenticated
  using ((select auth.uid()) in (sender, recipient));

create policy "messages: send as self" on public.messages
  for insert to authenticated
  with check (sender = (select auth.uid()));

-- Мгновенная доставка новых сообщений
alter publication supabase_realtime add table public.messages;

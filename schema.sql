-- DROPZONE ONLINE : à exécuter dans Supabase > SQL Editor
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null default 'Joueur',
  elo integer not null default 1000,
  created_at timestamptz not null default now()
);

create table if not exists public.games (
  id uuid primary key default gen_random_uuid(),
  player1 uuid not null references public.profiles(id),
  player2 uuid not null references public.profiles(id),
  status text not null default 'active' check (status in ('active','finished','cancelled')),
  board jsonb not null default '[]'::jsonb,
  current_turn uuid,
  winner uuid references public.profiles(id),
  created_at timestamptz not null default now()
);

create table if not exists public.match_queue (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  status text not null default 'waiting' check (status in ('waiting','matched')),
  game_id uuid references public.games(id) on delete set null,
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.profiles(id, username)
  values (new.id, coalesce(nullif(new.raw_user_meta_data->>'username',''), split_part(new.email,'@',1), 'Joueur'))
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
for each row execute procedure public.handle_new_user();

alter table public.profiles enable row level security;
alter table public.games enable row level security;
alter table public.match_queue enable row level security;

drop policy if exists "profiles readable by authenticated" on public.profiles;
create policy "profiles readable by authenticated" on public.profiles
for select to authenticated using (true);
drop policy if exists "users update own profile" on public.profiles;
create policy "users update own profile" on public.profiles
for update to authenticated using (auth.uid() = id) with check (auth.uid() = id);

drop policy if exists "players read own games" on public.games;
create policy "players read own games" on public.games
for select to authenticated using (auth.uid() = player1 or auth.uid() = player2);

drop policy if exists "users read own queue row" on public.match_queue;
create policy "users read own queue row" on public.match_queue
for select to authenticated using (auth.uid() = user_id);

create or replace function public.join_matchmaking_queue()
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  me uuid := auth.uid();
  opponent uuid;
  new_game uuid;
begin
  if me is null then raise exception 'Authentification requise'; end if;
  insert into public.profiles(id) values (me) on conflict (id) do nothing;

  -- Rejoindre à nouveau une partie déjà créée si la demande est répétée.
  select game_id into new_game from public.match_queue
    where user_id = me and status = 'matched' and game_id is not null;
  if new_game is not null then return jsonb_build_object('game_id', new_game); end if;

  insert into public.match_queue(user_id,status,game_id,created_at)
  values(me,'waiting',null,now())
  on conflict(user_id) do update set status='waiting', game_id=null, created_at=now();

  select user_id into opponent
  from public.match_queue
  where status='waiting' and user_id <> me
  order by created_at
  for update skip locked
  limit 1;

  if opponent is null then
    return jsonb_build_object('status','waiting');
  end if;

  insert into public.games(player1,player2,current_turn)
  values(opponent,me,opponent)
  returning id into new_game;

  update public.match_queue set status='matched', game_id=new_game
  where user_id in (me,opponent);

  return jsonb_build_object('game_id',new_game);
end;
$$;

create or replace function public.leave_matchmaking_queue()
returns void language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null then raise exception 'Authentification requise'; end if;
  delete from public.match_queue where user_id=auth.uid() and status='waiting';
end;
$$;

revoke all on function public.join_matchmaking_queue() from public;
revoke all on function public.leave_matchmaking_queue() from public;
grant execute on function public.join_matchmaking_queue() to authenticated;
grant execute on function public.leave_matchmaking_queue() to authenticated;

grant select on public.profiles, public.games, public.match_queue to authenticated;
grant update(username) on public.profiles to authenticated;

-- Pour le suivi temps réel, active la table public.games dans
-- Database > Publications > supabase_realtime après avoir exécuté ce script.

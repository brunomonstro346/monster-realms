-- MONSTER REALMS - Ligas (Bronze, Ouro, Platina, Mestre) + Ranqueada PvP ao vivo
-- Rode tudo de uma vez no Supabase > SQL Editor (tradução do Chrome DESLIGADA).

-- 1) Liga na ranqueada de baralhos
alter table public.mr_rank_decks add column if not exists tier int not null default 0;
alter table public.mr_rank_decks add column if not exists ws int not null default 0;
alter table public.mr_rank_decks add column if not exists ls int not null default 0;

-- 2) Ranqueada PvP (jogador contra jogador ao vivo)
create table if not exists public.mr_pvp_players(
  user_id uuid primary key references auth.users(id) on delete cascade,
  nick text not null default 'Jogador',
  tier int not null default 0, ws int not null default 0, ls int not null default 0,
  rating int not null default 1000, wins int not null default 0, losses int not null default 0,
  updated_at timestamptz not null default now());
create table if not exists public.mr_pvp_matches(
  id uuid primary key default gen_random_uuid(),
  season int not null,
  a uuid not null references auth.users(id) on delete cascade,
  b uuid not null references auth.users(id) on delete cascade,
  started_at timestamptz not null default now(),
  joined_at timestamptz,
  a_res text, b_res text,
  finished_at timestamptz, result text);
create index if not exists mr_pvp_matches_a on public.mr_pvp_matches(a, started_at);
create index if not exists mr_pvp_matches_open on public.mr_pvp_matches(finished_at, started_at);
alter table public.mr_pvp_players enable row level security;
alter table public.mr_pvp_matches enable row level security;
revoke all on public.mr_pvp_players, public.mr_pvp_matches from anon, authenticated;

-- 3) prêmios separados por modo
alter table public.mr_rewards add column if not exists mode text not null default 'deck';
alter table public.mr_rewards drop constraint if exists mr_rewards_pkey;
alter table public.mr_rewards add primary key (season, user_id, mode);

-- Regra das ligas: 3 níveis por liga; vitórias seguidas para subir:
-- Bronze 3, Ouro 4, Platina 5, Mestre 6. Mestre 3 é o topo.
-- Derrota zera a sequência; 3 derrotas seguidas descem 1 nível.
create or replace function public.mr_tier_step(p_tier int, p_ws int, p_ls int, p_win boolean,
  out tier int, out ws int, out ls int)
language plpgsql immutable as $$
declare need int;
begin
  tier := p_tier; ws := p_ws; ls := p_ls;
  need := case when tier < 3 then 3 when tier < 6 then 4 when tier < 9 then 5 else 6 end;
  if p_win then
    ls := 0; ws := ws + 1;
    if ws >= need then
      if tier < 11 then tier := tier + 1; ws := 0; else ws := need; end if;
    end if;
  else
    ws := 0; ls := ls + 1;
    if ls >= 3 then tier := greatest(0, tier - 1); ls := 0; end if;
  end if;
end $$;

-- Fim de temporada: prêmios dos dois rankings e cada um desce 1 liga
create or replace function public.mr_tick() returns int
language plpgsql security definer set search_path = public as $$
declare s public.mr_seasons;
begin
  perform pg_advisory_xact_lock(7342001);
  select * into s from public.mr_seasons order by id desc limit 1;
  if s.id is null then
    insert into public.mr_seasons values (1, now(), now() + interval '15 days') returning * into s;
  end if;
  while now() >= s.ends_at loop
    insert into public.mr_rewards(season, user_id, place, coins, mode)
      select s.id, t.user_id, t.rn,
        case when t.rn = 1 then 2000 when t.rn <= 3 then 1200 when t.rn <= 10 then 600 else 300 end, 'deck'
      from (select user_id, row_number() over (order by tier desc, rating desc, wins desc, updated_at asc) as rn
            from public.mr_rank_decks where wins + losses > 0) t
      where t.rn <= 30 on conflict do nothing;
    insert into public.mr_rewards(season, user_id, place, coins, mode)
      select s.id, t.user_id, t.rn,
        case when t.rn = 1 then 2000 when t.rn <= 3 then 1200 when t.rn <= 10 then 600 else 300 end, 'pvp'
      from (select user_id, row_number() over (order by tier desc, rating desc, wins desc, updated_at asc) as rn
            from public.mr_pvp_players where wins + losses > 0) t
      where t.rn <= 30 on conflict do nothing;
    update public.mr_rank_decks set rating = 1000 + (rating - 1000) / 2, wins = 0, losses = 0,
      tier = greatest(0, tier - 3), ws = 0, ls = 0, season = s.id + 1;
    update public.mr_pvp_players set rating = 1000 + (rating - 1000) / 2, wins = 0, losses = 0,
      tier = greatest(0, tier - 3), ws = 0, ls = 0;
    insert into public.mr_seasons values (s.id + 1, s.ends_at, s.ends_at + interval '15 days') returning * into s;
  end loop;
  return s.id;
end $$;

-- Pontos e liga do desafiante na ranqueada de baralhos (o servidor calcula)
create or replace function public.mr_settle(p_match uuid, p_win boolean) returns json
language plpgsql security definer set search_path = public as $$
declare m public.mr_matches; a public.mr_rank_decks; b public.mr_rank_decks;
  ea float; da int; db int; farm int := 0; st record;
begin
  select * into m from public.mr_matches where id = p_match for update;
  if m.id is null or m.finished_at is not null then return null; end if;
  if p_win and now() - m.started_at < interval '45 seconds' then
    update public.mr_matches set finished_at = now(), result = 'void', delta = 0 where id = m.id;
    return json_build_object('delta', 0, 'void', true);
  end if;
  select * into a from public.mr_rank_decks where user_id = m.challenger for update;
  select * into b from public.mr_rank_decks where user_id = m.defender for update;
  if a.user_id is null then
    update public.mr_matches set finished_at = now(), result = 'void', delta = 0 where id = m.id;
    return json_build_object('delta', 0, 'void', true);
  end if;
  ea := 1.0 / (1.0 + power(10.0, (coalesce(b.rating, 1000) - a.rating) / 400.0));
  da := round(32 * ((case when p_win then 1 else 0 end) - ea));
  if p_win then
    select count(*) into farm from public.mr_matches
      where challenger = m.challenger and defender = m.defender and result = 'win'
        and finished_at > now() - interval '1 day';
    if farm >= 3 then da := 0; elsif da < 1 then da := 1; end if;
  elsif da > -1 then da := -1;
  end if;
  db := -round(da / 2.0);
  select * into st from public.mr_tier_step(a.tier, a.ws, a.ls, p_win);
  if farm >= 3 then st.tier := a.tier; st.ws := a.ws; st.ls := a.ls; end if;
  update public.mr_rank_decks set rating = greatest(0, rating + da),
    wins = wins + (case when p_win then 1 else 0 end), losses = losses + (case when p_win then 0 else 1 end),
    tier = st.tier, ws = st.ws, ls = st.ls
    where user_id = a.user_id;
  if b.user_id is not null then
    update public.mr_rank_decks set rating = greatest(0, rating + db),
      wins = wins + (case when p_win then 0 else 1 end), losses = losses + (case when p_win then 1 else 0 end)
      where user_id = b.user_id;
  end if;
  update public.mr_matches set finished_at = now(), result = case when p_win then 'win' else 'loss' end, delta = da
    where id = m.id;
  return json_build_object('delta', da, 'rating', greatest(0, a.rating + da), 'farm', farm >= 3,
    'tier', st.tier, 'ws', st.ws, 'ls', st.ls, 'up', st.tier > a.tier, 'down', st.tier < a.tier);
end $$;

-- Ranking de baralhos (agora ordenado pela liga)
create or replace function public.mr_ranking() returns json
language plpgsql security definer set search_path = public as $$
declare sid int; s public.mr_seasons; me uuid := auth.uid();
begin
  sid := public.mr_tick();
  select * into s from public.mr_seasons where id = sid;
  return json_build_object(
    'season', s.id, 'ends_at', s.ends_at, 'now', now(),
    'top', coalesce((select json_agg(x order by x.tier desc, x.rating desc, x.wins desc) from (
        select user_id as id, (user_id = me) as me, nick, chr, el, rating, wins, losses, tier
        from public.mr_rank_decks order by tier desc, rating desc, wins desc, updated_at asc limit 30) x), '[]'::json),
    'mine', (select json_build_object('rating', d.rating, 'wins', d.wins, 'losses', d.losses, 'tier', d.tier, 'ws', d.ws, 'ls', d.ls,
        'pos', (select count(*) + 1 from public.mr_rank_decks d2 where d2.tier > d.tier or (d2.tier = d.tier and d2.rating > d.rating)))
        from public.mr_rank_decks d where d.user_id = me),
    'prize', coalesce((select sum(coins) from public.mr_rewards where user_id = me and not claimed), 0));
end $$;

-- ===== PvP ao vivo =====
-- aplica o resultado de uma partida PvP (interna)
create or replace function public.mr_pvp_apply(p_match uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m public.mr_pvp_matches; pa public.mr_pvp_players; pb public.mr_pvp_players;
  winner uuid; loser uuid; ea float; d int; farm int; st record; ok boolean;
begin
  select * into m from public.mr_pvp_matches where id = p_match for update;
  if m.id is null or m.finished_at is not null then return; end if;
  -- quem ganhou: os dois relatos precisam bater; com um relato só, vale se a partida já acabou há 10 min
  if m.a_res is not null and m.b_res is not null then
    if m.a_res = m.b_res then
      update public.mr_pvp_matches set finished_at = now(), result = 'void' where id = m.id; return; end if;
    winner := case when m.a_res = 'win' then m.a else m.b end;
  elsif m.a_res is not null or m.b_res is not null then
    if now() - m.started_at < interval '10 minutes' then return; end if;
    if m.a_res is not null then winner := case when m.a_res = 'win' then m.a else m.b end;
    else winner := case when m.b_res = 'win' then m.b else m.a end; end if;
    if m.joined_at is null then
      update public.mr_pvp_matches set finished_at = now(), result = 'void' where id = m.id; return; end if;
  else
    if now() - m.started_at < interval '30 minutes' then return; end if;
    update public.mr_pvp_matches set finished_at = now(), result = 'void' where id = m.id; return;
  end if;
  loser := case when winner = m.a then m.b else m.a end;
  select count(*) into farm from public.mr_pvp_matches where result = 'win:' || winner::text
    and ((a = winner and b = loser) or (a = loser and b = winner)) and finished_at > now() - interval '1 day';
  select * into pa from public.mr_pvp_players where user_id = winner for update;
  select * into pb from public.mr_pvp_players where user_id = loser for update;
  if pa.user_id is null or pb.user_id is null then
    update public.mr_pvp_matches set finished_at = now(), result = 'void' where id = m.id; return; end if;
  ok := farm < 3;
  ea := 1.0 / (1.0 + power(10.0, (pb.rating - pa.rating) / 400.0));
  d := greatest(1, round(32 * (1 - ea)));
  if ok then
    select * into st from public.mr_tier_step(pa.tier, pa.ws, pa.ls, true);
    update public.mr_pvp_players set rating = rating + d, wins = wins + 1, tier = st.tier, ws = st.ws, ls = st.ls, updated_at = now() where user_id = winner;
    select * into st from public.mr_tier_step(pb.tier, pb.ws, pb.ls, false);
    update public.mr_pvp_players set rating = greatest(0, rating - d), losses = losses + 1, tier = st.tier, ws = st.ws, ls = st.ls, updated_at = now() where user_id = loser;
  end if;
  update public.mr_pvp_matches set finished_at = now(), result = 'win:' || winner::text where id = m.id;
end $$;

create or replace function public.mr_pvp_settle_old() returns void
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in select id from public.mr_pvp_matches where finished_at is null
      and started_at < now() - interval '10 minutes' order by started_at limit 50 loop
    perform public.mr_pvp_apply(r.id);
  end loop;
end $$;

create or replace function public.mr_pvp_me(p_nick text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'login'; end if;
  insert into public.mr_pvp_players(user_id, nick) values (auth.uid(), left(coalesce(nullif(trim(p_nick), ''), 'Jogador'), 14))
    on conflict (user_id) do update set nick = excluded.nick;
end $$;

-- quem criou a partida (anfitrião) registra o duelo
create or replace function public.mr_pvp_start(p_opp uuid, p_nick text) returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); sid int; mid uuid; cnt int;
begin
  if me is null then raise exception 'login'; end if;
  if p_opp = me then raise exception 'oponente invalido'; end if;
  if not exists (select 1 from auth.users where id = p_opp) then raise exception 'oponente invalido'; end if;
  perform public.mr_pvp_me(p_nick);
  insert into public.mr_pvp_players(user_id) values (p_opp) on conflict do nothing;
  sid := public.mr_tick();
  perform public.mr_pvp_settle_old();
  select count(*) into cnt from public.mr_pvp_matches where (a = me or b = me) and started_at > now() - interval '1 day';
  if cnt >= 40 then raise exception 'limite de 40 duelos ranqueados por dia'; end if;
  if exists (select 1 from public.mr_pvp_matches where a = me and started_at > now() - interval '40 seconds') then
    raise exception 'aguarde alguns segundos'; end if;
  insert into public.mr_pvp_matches(season, a, b) values (sid, me, p_opp) returning id into mid;
  return mid;
end $$;

-- o convidado confirma que está no duelo
create or replace function public.mr_pvp_join(p_match uuid, p_nick text) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'login'; end if;
  perform public.mr_pvp_me(p_nick);
  update public.mr_pvp_matches set joined_at = coalesce(joined_at, now())
    where id = p_match and b = auth.uid() and finished_at is null and started_at > now() - interval '2 minutes';
  return found;
end $$;

-- cada jogador informa se ganhou; o servidor só aplica quando os relatos batem
create or replace function public.mr_pvp_report(p_match uuid, p_win boolean) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); m public.mr_pvp_matches; p public.mr_pvp_players;
begin
  if me is null then raise exception 'login'; end if;
  select * into m from public.mr_pvp_matches where id = p_match for update;
  if m.id is null or (m.a <> me and m.b <> me) then raise exception 'partida invalida'; end if;
  if p_win and now() - m.started_at < interval '45 seconds' then
    update public.mr_pvp_matches set finished_at = now(), result = 'void' where id = m.id and finished_at is null;
    return json_build_object('void', true); end if;
  if m.a = me then update public.mr_pvp_matches set a_res = coalesce(a_res, case when p_win then 'win' else 'loss' end) where id = m.id;
  else update public.mr_pvp_matches set b_res = coalesce(b_res, case when p_win then 'win' else 'loss' end) where id = m.id; end if;
  perform public.mr_pvp_apply(m.id);
  select * into m from public.mr_pvp_matches where id = p_match;
  select * into p from public.mr_pvp_players where user_id = me;
  return json_build_object('done', m.finished_at is not null, 'result', m.result,
    'tier', p.tier, 'ws', p.ws, 'ls', p.ls, 'rating', p.rating);
end $$;

create or replace function public.mr_pvp_ranking() returns json
language plpgsql security definer set search_path = public as $$
declare sid int; s public.mr_seasons; me uuid := auth.uid();
begin
  sid := public.mr_tick();
  perform public.mr_pvp_settle_old();
  select * into s from public.mr_seasons where id = sid;
  return json_build_object(
    'season', s.id, 'ends_at', s.ends_at, 'now', now(),
    'top', coalesce((select json_agg(x order by x.tier desc, x.rating desc, x.wins desc) from (
        select (user_id = me) as me, nick, tier, rating, wins, losses
        from public.mr_pvp_players where wins + losses > 0
        order by tier desc, rating desc, wins desc, updated_at asc limit 30) x), '[]'::json),
    'mine', (select json_build_object('rating', d.rating, 'wins', d.wins, 'losses', d.losses, 'tier', d.tier, 'ws', d.ws, 'ls', d.ls,
        'pos', (select count(*) + 1 from public.mr_pvp_players d2 where d2.wins + d2.losses > 0 and (d2.tier > d.tier or (d2.tier = d.tier and d2.rating > d.rating))))
        from public.mr_pvp_players d where d.user_id = me),
    'prize', coalesce((select sum(coins) from public.mr_rewards where user_id = me and not claimed), 0));
end $$;

revoke execute on function public.mr_tick() from public, anon, authenticated;
revoke execute on function public.mr_settle(uuid, boolean) from public, anon, authenticated;
revoke execute on function public.mr_pvp_apply(uuid) from public, anon, authenticated;
revoke execute on function public.mr_pvp_settle_old() from public, anon, authenticated;
revoke execute on function public.mr_pvp_me(text) from public, anon, authenticated;
revoke execute on function public.mr_pvp_start(uuid, text) from public, anon;
revoke execute on function public.mr_pvp_join(uuid, text) from public, anon;
revoke execute on function public.mr_pvp_report(uuid, boolean) from public, anon;
grant execute on function public.mr_ranking() to anon, authenticated;
grant execute on function public.mr_pvp_ranking() to anon, authenticated;
grant execute on function public.mr_pvp_start(uuid, text) to authenticated;
grant execute on function public.mr_pvp_join(uuid, text) to authenticated;
grant execute on function public.mr_pvp_report(uuid, boolean) to authenticated;

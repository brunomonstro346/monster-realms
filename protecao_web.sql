-- MONSTER REALMS - PROTECAO CONTRA TRAPACA (rode DEPOIS do ligas.sql)
-- Supabase > SQL Editor > New query > cole tudo > Run  (traducao do Chrome DESLIGADA)
-- Pode rodar mais de uma vez sem problema.

-- 1) Lista de contas banidas
create table if not exists public.mr_bans(
  user_id uuid primary key references auth.users(id) on delete cascade,
  reason text, at timestamptz not null default now());
alter table public.mr_bans enable row level security;
revoke all on public.mr_bans from anon, authenticated;

create or replace function public.mr_banned(u uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from public.mr_bans where user_id = u) $$;

-- 2) Conta banida nao entra no ranking nem comeca partida ranqueada
create or replace function public.mr_ban_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'mr_matches' then
    if public.mr_banned(new.challenger) then raise exception 'conta suspensa por suspeita de trapaca'; end if;
  elsif tg_table_name = 'mr_pvp_matches' then
    if public.mr_banned(new.a) then raise exception 'conta suspensa por suspeita de trapaca'; end if;
    if public.mr_banned(new.b) then raise exception 'oponente suspenso, procure outro duelo'; end if;
  else
    if public.mr_banned(new.user_id) then
      if auth.uid() is not null and new.user_id <> auth.uid() then raise exception 'oponente suspenso, procure outro duelo'; end if;
      raise exception 'conta suspensa por suspeita de trapaca'; end if;
  end if;
  return new;
end $$;
drop trigger if exists mr_ban_guard on public.mr_matches;
create trigger mr_ban_guard before insert on public.mr_matches for each row execute function public.mr_ban_guard();
drop trigger if exists mr_ban_guard on public.mr_pvp_matches;
create trigger mr_ban_guard before insert on public.mr_pvp_matches for each row execute function public.mr_ban_guard();
drop trigger if exists mr_ban_guard on public.mr_rank_decks;
create trigger mr_ban_guard before insert on public.mr_rank_decks for each row execute function public.mr_ban_guard();
drop trigger if exists mr_ban_guard on public.mr_pvp_players;
create trigger mr_ban_guard before insert on public.mr_pvp_players for each row execute function public.mr_ban_guard();

-- 3) Regras mais duras: vitoria com menos de 90 s nao vale; no maximo 25 vitorias que contam por dia em cada modo
create or replace function public.mr_settle(p_match uuid, p_win boolean) returns json
language plpgsql security definer set search_path = public as $$
declare m public.mr_matches; a public.mr_rank_decks; b public.mr_rank_decks;
  ea float; da int; db int; farm int := 0; st record;
begin
  select * into m from public.mr_matches where id = p_match for update;
  if m.id is null or m.finished_at is not null then return null; end if;
  if public.mr_banned(m.challenger) then
    update public.mr_matches set finished_at = now(), result = 'void', delta = 0 where id = m.id;
    return json_build_object('delta', 0, 'void', true, 'ban', true);
  end if;
  if p_win and now() - m.started_at < interval '90 seconds' then
    update public.mr_matches set finished_at = now(), result = 'void', delta = 0 where id = m.id;
    return json_build_object('delta', 0, 'void', true);
  end if;
  if p_win and (select count(*) from public.mr_matches where challenger = m.challenger and result = 'win'
      and finished_at > now() - interval '1 day') >= 25 then
    update public.mr_matches set finished_at = now(), result = 'cap', delta = 0 where id = m.id;
    return json_build_object('delta', 0, 'cap', true);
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

create or replace function public.mr_pvp_apply(p_match uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m public.mr_pvp_matches; pa public.mr_pvp_players; pb public.mr_pvp_players;
  winner uuid; loser uuid; ea float; d int; farm int; st record; ok boolean;
begin
  select * into m from public.mr_pvp_matches where id = p_match for update;
  if m.id is null or m.finished_at is not null then return; end if;
  -- quem ganhou: os dois relatos precisam bater; com um relato so, vale se a partida ja acabou ha 10 min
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
  ok := farm < 3 and not public.mr_banned(winner) and not public.mr_banned(loser)
    and (select count(*) from public.mr_pvp_matches where result = 'win:' || winner::text
         and finished_at > now() - interval '1 day') < 25;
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

create or replace function public.mr_pvp_report(p_match uuid, p_win boolean) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); m public.mr_pvp_matches; p public.mr_pvp_players;
begin
  if me is null then raise exception 'login'; end if;
  select * into m from public.mr_pvp_matches where id = p_match for update;
  if m.id is null or (m.a <> me and m.b <> me) then raise exception 'partida invalida'; end if;
  if p_win and now() - m.started_at < interval '90 seconds' then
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

-- 4) Ferramentas so para VOCE (rodam no SQL Editor; o jogo nao consegue chamar)
-- Ver suspeitos:   select * from mr_suspeitos();
-- Banir:           select mr_banir('email@gmail.com', 'motivo');
-- Desbanir:        select mr_desbanir('email@gmail.com');
create or replace function public.mr_suspeitos()
returns table(email text, modo text, nick text, liga int, vitorias int, derrotas int, taxa_vitoria int,
  vitorias_24h bigint, vitorias_rapidas_24h bigint, banido boolean)
language sql stable security definer set search_path = public as $$
  select u.email::text, 'baralho', d.nick, d.tier, d.wins, d.losses,
    (100 * d.wins / greatest(1, d.wins + d.losses))::int,
    (select count(*) from public.mr_matches x where x.challenger = d.user_id and x.result = 'win' and x.finished_at > now() - interval '1 day'),
    (select count(*) from public.mr_matches x where x.challenger = d.user_id and x.result = 'win' and x.finished_at > now() - interval '1 day'
       and x.finished_at - x.started_at < interval '3 minutes'),
    public.mr_banned(d.user_id)
  from public.mr_rank_decks d join auth.users u on u.id = d.user_id
  where d.wins >= 10
  union all
  select u.email::text, 'pvp', p.nick, p.tier, p.wins, p.losses,
    (100 * p.wins / greatest(1, p.wins + p.losses))::int,
    (select count(*) from public.mr_pvp_matches x where x.result = 'win:' || p.user_id::text and x.finished_at > now() - interval '1 day'),
    (select count(*) from public.mr_pvp_matches x where x.result = 'win:' || p.user_id::text and x.finished_at > now() - interval '1 day'
       and x.finished_at - x.started_at < interval '3 minutes'),
    public.mr_banned(p.user_id)
  from public.mr_pvp_players p join auth.users u on u.id = p.user_id
  where p.wins >= 10
  order by 9 desc, 7 desc $$;

create or replace function public.mr_banir(p_email text, p_motivo text default 'trapaca') returns text
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  select id into u from auth.users where lower(email) = lower(trim(p_email));
  if u is null then return 'Email nao encontrado: ' || p_email; end if;
  insert into public.mr_bans(user_id, reason) values (u, p_motivo) on conflict (user_id) do update set reason = excluded.reason, at = now();
  delete from public.mr_rank_decks where user_id = u;
  delete from public.mr_pvp_players where user_id = u;
  delete from public.mr_rewards where user_id = u and not claimed;
  return 'Banido e removido dos rankings: ' || p_email;
end $$;

create or replace function public.mr_desbanir(p_email text) returns text
language plpgsql security definer set search_path = public as $$
declare u uuid;
begin
  select id into u from auth.users where lower(email) = lower(trim(p_email));
  if u is null then return 'Email nao encontrado: ' || p_email; end if;
  delete from public.mr_bans where user_id = u;
  return 'Desbanido: ' || p_email || ' (comeca do zero no ranking)';
end $$;

revoke execute on function public.mr_banned(uuid) from public, anon, authenticated;
revoke execute on function public.mr_ban_guard() from public, anon, authenticated;
revoke execute on function public.mr_suspeitos() from public, anon, authenticated;
revoke execute on function public.mr_banir(text, text) from public, anon, authenticated;
revoke execute on function public.mr_desbanir(text) from public, anon, authenticated;
revoke execute on function public.mr_settle(uuid, boolean) from public, anon, authenticated;
revoke execute on function public.mr_pvp_apply(uuid) from public, anon, authenticated;
revoke execute on function public.mr_tier_step(int, int, int, boolean) from public, anon, authenticated;
revoke execute on function public.mr_pvp_report(uuid, boolean) from public, anon;
grant execute on function public.mr_pvp_report(uuid, boolean) to authenticated;

-- 5) Save na nuvem: cada conta so le e grava o PROPRIO save
do $$
declare pol record;
begin
  if to_regclass('public.mr_players') is not null then
    execute 'alter table public.mr_players enable row level security';
    for pol in select policyname from pg_policies where schemaname = 'public' and tablename = 'mr_players' loop
      execute format('drop policy %I on public.mr_players', pol.policyname);
    end loop;
    execute 'create policy mr_players_ler on public.mr_players for select to authenticated using (id = auth.uid())';
    execute 'create policy mr_players_criar on public.mr_players for insert to authenticated with check (id = auth.uid())';
    execute 'create policy mr_players_mudar on public.mr_players for update to authenticated using (id = auth.uid()) with check (id = auth.uid())';
    execute 'revoke all on public.mr_players from anon';
    execute 'revoke delete, truncate, references, trigger on public.mr_players from authenticated';
    execute 'grant select, insert, update on public.mr_players to authenticated';
  end if;
end $$;

-- 6) Tabelas antigas do ranking (versao velha do jogo): trancadas
do $$
declare t text; pol record;
begin
  foreach t in array array['ranked_decks', 'ranked_matches'] loop
    if to_regclass('public.' || t) is not null then
      execute format('alter table public.%I enable row level security', t);
      for pol in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
        execute format('drop policy %I on public.%I', pol.policyname, t);
      end loop;
      execute format('revoke all on public.%I from anon, authenticated', t);
    end if;
  end loop;
end $$;

-- 7) Conferencia final: deve mostrar "TUDO PROTEGIDO"
select case when count(*) = 0 then 'TUDO PROTEGIDO' else 'ATENCAO, tabela sem protecao: ' || string_agg(tablename, ', ') end as resultado
from pg_tables where schemaname = 'public' and not rowsecurity;

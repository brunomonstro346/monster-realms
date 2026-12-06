-- MONSTER REALMS - AMIGOS, PERFIL DO JOGADOR E CHAT AO VIVO
-- Supabase > SQL Editor > New query > cole tudo > Run (traducao do Chrome DESLIGADA). Pode rodar de novo sem problema.

-- ===== Tabelas =====
create table if not exists public.mr_profiles(
  user_id uuid primary key references auth.users(id) on delete cascade,
  code text unique not null,
  nick text not null default 'Jogador',
  chr text not null default '',
  frame text not null default '',
  games int not null default 0, gw int not null default 0,
  dk_w int not null default 0, dk_l int not null default 0,
  pv_w int not null default 0, pv_l int not null default 0,
  mestre_dk int not null default 0, mestre_pv int not null default 0,
  best_dk int not null default 0, best_pv int not null default 0,
  strikes int not null default 0, mute_until timestamptz,
  last_seen timestamptz not null default now(),
  created_at timestamptz not null default now());
create index if not exists mr_profiles_nick on public.mr_profiles(lower(nick));

create table if not exists public.mr_friends(
  a uuid not null references auth.users(id) on delete cascade,
  b uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending',
  from_user uuid not null,
  at timestamptz not null default now(),
  primary key(a, b), check (a < b));

create table if not exists public.mr_chat(
  id bigserial primary key,
  room text not null,
  user_id uuid not null references auth.users(id) on delete cascade,
  msg text not null,
  at timestamptz not null default now());
create index if not exists mr_chat_room on public.mr_chat(room, id);
create index if not exists mr_chat_user on public.mr_chat(user_id, at);

-- palavras bloqueadas: t = palavra inteira, s = pedaco dentro de qualquer palavra
create table if not exists public.mr_badwords(w text primary key, mode text not null default 't');

alter table public.mr_profiles enable row level security;
alter table public.mr_friends enable row level security;
alter table public.mr_chat enable row level security;
alter table public.mr_badwords enable row level security;
revoke all on public.mr_profiles, public.mr_friends, public.mr_chat, public.mr_badwords from anon, authenticated;

-- ===== Filtro de xingamentos e preconceito =====
create or replace function public.mr_norm(t text) returns text
language sql immutable as $$
  select regexp_replace(regexp_replace(
    translate(lower(coalesce(t, '')),
      U&'\00E1\00E0\00E2\00E3\00E4\00E5\00E9\00E8\00EA\00EB\00ED\00EC\00EE\00EF\00F3\00F2\00F4\00F5\00F6\00FA\00F9\00FB\00FC\00E7\00F1\00FD\00FF@4310!$57|\20AC',
      'aaaaaaeeeeiiiiooooouuuucnyyaaeioissti ie'),
    '[^a-z ]+', ' ', 'g'), '(.)\1+', '\1', 'g') $$;

insert into public.mr_badwords(w, mode) select public.mr_norm(x), 't' from unnest(array[
 'puta','puto','putinha','putinho','putas','putos','porra','porras','cu','cus','cuzinho','krl','kct','pqp','vsf','tnc','fdp','vtnc','vtmnc','tmnc','vtc','pnc',
 'merda','merdas','bosta','cacete','corno','corna','cornos','vadia','vadias','piranha','biscate','rapariga','quenga',
 'viado','viadinho','viados','bicha','bichinha','baitola','boiola','sapatao','sapata','traveco','travecos','gayzao',
 'macaco','macaca','macacos','crioulo','crioula','tiziu','neguinho','negrinho','niga','niger','nigga','nigger','preto sujo',
 'idiota','imbecil','otario','otaria','babaca','arrombado','arrombada','retardado','retardada','mongol','mongoloide','aleijado','debil',
 'rola','xota','xereca','pica','piroca','pau no cu','fode','fodeu','foda','fodas','fuder','fudeu','fudido','fodido','foder',
 'desgraca','desgracado','desgracada','lazarento','lazarenta','escroto','escrota','nojento','nojenta','safado','safada',
 'nazi','nazista','hitler','heil','kkk','fuck','fucking','shit','bitch','asshole','cunt','dick','faggot','fag','retard','whore','slut'
]) x on conflict do nothing;
insert into public.mr_badwords(w, mode) select public.mr_norm(x), 's' from unnest(array[
 'filhodaputa','filhadaputa','filhodeumaputa','putaqueopariu','putaqpariu','fodase','vaitomarnocu','tomarnocu','vaisefoder',
 'arrombad','desgracad','vagabund','buceta','boceta','piroca','caralh','cuzao','cusao','retardad','mongoloid','punheta','siririca',
 'xoxota','fudid','fodid','viadinh','macacoimundo','voltapraafrica','fuck','shit','bitch','nigger','nigga','faggot','motherfuck'
]) x on conflict do nothing;

create or replace function public.mr_bad(t text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare n text; sq text; tok text; joined text := ''; toks text[];
begin
  n := ' ' || public.mr_norm(t) || ' ';
  sq := replace(n, ' ', '');
  if exists (select 1 from public.mr_badwords where mode = 's' and position(w in sq) > 0) then return true; end if;
  if exists (select 1 from public.mr_badwords where mode = 't' and position(' ' || w || ' ' in n) > 0) then return true; end if;
  -- letras soltas ("p u t a") viram uma palavra so
  toks := regexp_split_to_array(trim(n), ' +');
  foreach tok in array toks loop
    if length(tok) = 1 then joined := joined || tok;
    else
      if length(joined) > 1 and exists (select 1 from public.mr_badwords where w = public.mr_norm(joined)) then return true; end if;
      joined := '';
    end if;
  end loop;
  if length(joined) > 1 and exists (select 1 from public.mr_badwords where w = public.mr_norm(joined)) then return true; end if;
  return false;
end $$;

-- ===== Estatisticas e vezes que chegou ao Mestre (o servidor conta sozinho) =====
create or replace function public.mr_prof_ensure(u uuid) returns void
language plpgsql security definer set search_path = public as $$
declare c text; i int := 0;
begin
  if exists (select 1 from public.mr_profiles where user_id = u) then return; end if;
  loop
    c := (select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') from generate_series(1, 6));
    begin
      insert into public.mr_profiles(user_id, code) values (u, c);
      return;
    exception when unique_violation then
      if exists (select 1 from public.mr_profiles where user_id = u) then return; end if;
      i := i + 1; if i > 20 then raise; end if;
    end;
  end loop;
end $$;

create or replace function public.mr_prof_track() returns trigger
language plpgsql security definer set search_path = public as $$
declare dw int := greatest(0, new.wins - old.wins); dl int := greatest(0, new.losses - old.losses); up int := 0;
begin
  if old.tier < 9 and new.tier >= 9 then up := 1; end if;
  if dw = 0 and dl = 0 and up = 0 and new.tier <= old.tier then return new; end if;
  perform public.mr_prof_ensure(new.user_id);
  if tg_table_name = 'mr_rank_decks' then
    update public.mr_profiles set dk_w = dk_w + dw, dk_l = dk_l + dl, mestre_dk = mestre_dk + up, best_dk = greatest(best_dk, new.tier) where user_id = new.user_id;
  else
    update public.mr_profiles set pv_w = pv_w + dw, pv_l = pv_l + dl, mestre_pv = mestre_pv + up, best_pv = greatest(best_pv, new.tier) where user_id = new.user_id;
  end if;
  return new;
end $$;
drop trigger if exists mr_prof_track on public.mr_rank_decks;
create trigger mr_prof_track after update on public.mr_rank_decks for each row execute function public.mr_prof_track();
drop trigger if exists mr_prof_track on public.mr_pvp_players;
create trigger mr_prof_track after update on public.mr_pvp_players for each row execute function public.mr_prof_track();

-- ===== Funcoes que o jogo usa =====
create or replace function public.mr_pub(p public.mr_profiles, me uuid) returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('id', p.user_id, 'code', p.code, 'nick', p.nick, 'chr', p.chr, 'frame', p.frame,
    'games', p.games, 'gw', p.gw, 'dk_w', p.dk_w, 'dk_l', p.dk_l, 'pv_w', p.pv_w, 'pv_l', p.pv_l,
    'mestre_dk', p.mestre_dk, 'mestre_pv', p.mestre_pv, 'best_dk', p.best_dk, 'best_pv', p.best_pv,
    'tier_dk', (select tier from public.mr_rank_decks where user_id = p.user_id),
    'tier_pv', (select tier from public.mr_pvp_players where user_id = p.user_id and wins + losses > 0),
    'online', p.last_seen > now() - interval '3 minutes', 'me', p.user_id = me,
    'friend', (select case when f.status = 'ok' then 'ok' when f.from_user = me then 'sent' else 'got' end
               from public.mr_friends f where f.a = least(p.user_id, me) and f.b = greatest(p.user_id, me)),
    'since', p.created_at) $$;

-- atualiza meu perfil (nick, guardiao, partidas) e marca online
create or replace function public.mr_me(p_nick text, p_chr text, p_games int, p_gw int) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); p public.mr_profiles; n text;
begin
  if me is null then raise exception 'login'; end if;
  perform public.mr_prof_ensure(me);
  n := left(regexp_replace(coalesce(p_nick, ''), '[<>&"]', '', 'g'), 14);
  if trim(n) = '' or public.mr_bad(n) then n := 'Jogador'; end if;
  update public.mr_profiles set nick = trim(n), chr = left(coalesce(p_chr, ''), 3),
    games = greatest(games, least(coalesce(p_games, 0), 1000000)), gw = greatest(gw, least(coalesce(p_gw, 0), coalesce(p_games, 0), 1000000)),
    last_seen = now()
    where user_id = me returning * into p;
  return public.mr_pub(p, me);
end $$;

create or replace function public.mr_profile(p_user uuid) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); p public.mr_profiles;
begin
  select * into p from public.mr_profiles where user_id = p_user;
  if p.user_id is null then raise exception 'jogador ainda nao tem perfil'; end if;
  return public.mr_pub(p, me);
end $$;

create or replace function public.mr_set_frame(p_frame text) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); p public.mr_profiles;
begin
  if me is null then raise exception 'login'; end if;
  select * into p from public.mr_profiles where user_id = me;
  if p_frame not in ('', 'mestre') then raise exception 'moldura invalida'; end if;
  if p_frame = 'mestre' and p.mestre_dk + p.mestre_pv = 0 then raise exception 'chegue ao Mestre para liberar essa moldura'; end if;
  update public.mr_profiles set frame = p_frame where user_id = me returning * into p;
  return public.mr_pub(p, me);
end $$;

-- pedido de amizade pelo ID (6 letras/numeros) ou pelo nick
create or replace function public.mr_friend_add(p_query text) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); q text := trim(coalesce(p_query, '')); u uuid; n int; f public.mr_friends;
begin
  if me is null then raise exception 'login'; end if;
  if public.mr_banned(me) then raise exception 'conta suspensa'; end if;
  perform public.mr_prof_ensure(me);
  select user_id into u from public.mr_profiles where code = upper(replace(q, '#', ''));
  if u is null then
    select count(*) into n from public.mr_profiles where lower(nick) = lower(q);
    if n = 0 then raise exception 'nenhum jogador com esse ID ou nick'; end if;
    if n > 1 then raise exception 'existem varios jogadores com esse nick: use o ID'; end if;
    select user_id into u from public.mr_profiles where lower(nick) = lower(q);
  end if;
  if u = me then raise exception 'esse e voce'; end if;
  select * into f from public.mr_friends where a = least(u, me) and b = greatest(u, me);
  if f.a is not null then
    if f.status = 'ok' then return U&'Voc\00EAs j\00E1 s\00E3o amigos.'; end if;
    if f.from_user = me then return U&'Pedido j\00E1 enviado. Aguarde a resposta.'; end if;
    update public.mr_friends set status = 'ok', at = now() where a = f.a and b = f.b;
    return U&'Pedido aceito! Agora voc\00EAs s\00E3o amigos.';
  end if;
  if (select count(*) from public.mr_friends where (a = me or b = me)) >= 200 then raise exception 'limite de 200 amigos e pedidos'; end if;
  if (select count(*) from public.mr_friends where from_user = me and at > now() - interval '1 hour') >= 30 then raise exception 'muitos pedidos, tente mais tarde'; end if;
  insert into public.mr_friends(a, b, from_user) values (least(u, me), greatest(u, me), me);
  return 'Pedido de amizade enviado!';
end $$;


-- pedido de amizade direto para o adversario da ranqueada
create or replace function public.mr_friend_add_id(p_user uuid) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if auth.uid() is null then raise exception 'login'; end if;
  perform public.mr_prof_ensure(p_user);
  select code into c from public.mr_profiles where user_id = p_user;
  if c is null then raise exception 'jogador nao encontrado'; end if;
  return public.mr_friend_add(c);
end $$;

create or replace function public.mr_friend_answer(p_user uuid, p_ok boolean) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then raise exception 'login'; end if;
  if p_ok then
    update public.mr_friends set status = 'ok', at = now()
      where a = least(p_user, me) and b = greatest(p_user, me) and status = 'pending' and from_user <> me;
    return U&'Agora voc\00EAs s\00E3o amigos!';
  end if;
  delete from public.mr_friends where a = least(p_user, me) and b = greatest(p_user, me);
  return 'Removido.';
end $$;

create or replace function public.mr_friends_list() returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); p public.mr_profiles;
begin
  if me is null then raise exception 'login'; end if;
  perform public.mr_prof_ensure(me);
  select * into p from public.mr_profiles where user_id = me;
  return json_build_object('me', public.mr_pub(p, me),
    'list', coalesce((select json_agg(x order by x.st, x.on desc, x.nick) from (
      select pr.user_id as id, pr.nick, pr.code, pr.chr, pr.frame,
        pr.last_seen > now() - interval '3 minutes' as on,
        case when f.status = 'ok' then 'ok' when f.from_user = me then 'sent' else 'got' end as st
      from public.mr_friends f
      join public.mr_profiles pr on pr.user_id = case when f.a = me then f.b else f.a end
      where f.a = me or f.b = me) x), '[]'::json));
end $$;

-- ===== Chat =====
-- sala: 'global' ou o id de um amigo (conversa privada)
create or replace function public.mr_room(p_room text, me uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare u uuid;
begin
  if p_room = 'global' then return 'global'; end if;
  begin u := p_room::uuid; exception when others then raise exception 'sala invalida'; end;
  if not exists (select 1 from public.mr_friends where a = least(u, me) and b = greatest(u, me) and status = 'ok') then
    raise exception 'voces precisam ser amigos para conversar'; end if;
  return 'dm:' || least(u, me)::text || ':' || greatest(u, me)::text;
end $$;

create or replace function public.mr_chat_send(p_room text, p_msg text) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); r text; m text; p public.mr_profiles;
begin
  if me is null then raise exception 'login'; end if;
  if public.mr_banned(me) then raise exception 'conta suspensa'; end if;
  r := public.mr_room(p_room, me);
  perform public.mr_prof_ensure(me);
  select * into p from public.mr_profiles where user_id = me for update;
  if p.mute_until is not null and p.mute_until > now() then
    raise exception 'chat bloqueado por % min por ofensas', ceil(extract(epoch from p.mute_until - now()) / 60)::int; end if;
  m := trim(regexp_replace(coalesce(p_msg, ''), '[\r\n\t]+', ' ', 'g'));
  if m = '' then raise exception 'mensagem vazia'; end if;
  if length(m) > 200 then raise exception 'mensagem muito longa (max 200)'; end if;
  if exists (select 1 from public.mr_chat where user_id = me and at > now() - interval '2 seconds') then raise exception 'calma, espere um pouco'; end if;
  if (select count(*) from public.mr_chat where user_id = me and at > now() - interval '1 minute') >= 15 then raise exception 'muitas mensagens, espere 1 minuto'; end if;
  if public.mr_bad(m) then
    if p.strikes + 1 >= 3 then
      update public.mr_profiles set strikes = 0, mute_until = now() + interval '15 minutes' where user_id = me;
      return json_build_object('ok', false, 'err', 'Mensagem bloqueada. Por insistir em ofensas, seu chat ficou bloqueado por 15 min.');
    end if;
    update public.mr_profiles set strikes = strikes + 1 where user_id = me;
    return json_build_object('ok', false, 'err', U&'Mensagem bloqueada: xingamentos e preconceito n\00E3o s\00E3o permitidos (aviso ' || (p.strikes + 1) || ' de 3).');
  end if;
  insert into public.mr_chat(room, user_id, msg) values (r, me, m);
  update public.mr_profiles set last_seen = now() where user_id = me;
  if random() < 0.02 then delete from public.mr_chat where at < now() - interval '3 days'; end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.mr_chat_list(p_room text, p_after bigint) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); r text;
begin
  if me is null then raise exception 'login'; end if;
  r := public.mr_room(p_room, me);
  update public.mr_profiles set last_seen = now() where user_id = me and last_seen < now() - interval '30 seconds';
  return coalesce((select json_agg(x order by x.id) from (
    select c.id, c.user_id as uid, coalesce(pr.nick, 'Jogador') as nick, coalesce(pr.chr, '') as chr, coalesce(pr.frame, '') as frame,
      c.msg, c.at, c.user_id = me as me
    from public.mr_chat c left join public.mr_profiles pr on pr.user_id = c.user_id
    where c.room = r and c.id > coalesce(p_after, 0) and not public.mr_banned(c.user_id)
    order by c.id desc limit 60) x), '[]'::json);
end $$;

-- ranking PvP agora envia o id (para abrir o perfil ao tocar no nome)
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
        select user_id as id, (user_id = me) as me, nick, tier, rating, wins, losses
        from public.mr_pvp_players where wins + losses > 0
        order by tier desc, rating desc, wins desc, updated_at asc limit 30) x), '[]'::json),
    'mine', (select json_build_object('rating', d.rating, 'wins', d.wins, 'losses', d.losses, 'tier', d.tier, 'ws', d.ws, 'ls', d.ls,
        'pos', (select count(*) + 1 from public.mr_pvp_players d2 where d2.wins + d2.losses > 0 and (d2.tier > d.tier or (d2.tier = d.tier and d2.rating > d.rating))))
        from public.mr_pvp_players d where d.user_id = me),
    'prize', coalesce((select sum(coins) from public.mr_rewards where user_id = me and not claimed), 0));
end $$;

-- quem ja esta no Mestre hoje ganha a contagem e a moldura
insert into public.mr_profiles(user_id, code)
  select u, upper(substr(md5(u::text || random()::text), 1, 6)) from (
    select user_id u from public.mr_rank_decks union select user_id from public.mr_pvp_players) z
  where not exists (select 1 from public.mr_profiles where user_id = z.u)
  on conflict do nothing;
update public.mr_profiles p set mestre_dk = greatest(mestre_dk, 1), best_dk = greatest(best_dk, d.tier)
  from public.mr_rank_decks d where d.user_id = p.user_id and d.tier >= 9;
update public.mr_profiles p set mestre_pv = greatest(mestre_pv, 1), best_pv = greatest(best_pv, d.tier)
  from public.mr_pvp_players d where d.user_id = p.user_id and d.tier >= 9;

-- permissoes: o jogo so chama estas funcoes; tabelas ficam trancadas
revoke execute on function public.mr_norm(text) from public, anon, authenticated;
revoke execute on function public.mr_bad(text) from public, anon, authenticated;
revoke execute on function public.mr_prof_ensure(uuid) from public, anon, authenticated;
revoke execute on function public.mr_prof_track() from public, anon, authenticated;
revoke execute on function public.mr_pub(public.mr_profiles, uuid) from public, anon, authenticated;
revoke execute on function public.mr_room(text, uuid) from public, anon, authenticated;
revoke execute on function public.mr_me(text, text, int, int) from public, anon;
revoke execute on function public.mr_profile(uuid) from public;
revoke execute on function public.mr_set_frame(text) from public, anon;
revoke execute on function public.mr_friend_add(text) from public, anon;
revoke execute on function public.mr_friend_answer(uuid, boolean) from public, anon;
revoke execute on function public.mr_friend_add_id(uuid) from public, anon;
grant execute on function public.mr_friend_add_id(uuid) to authenticated;
revoke execute on function public.mr_friends_list() from public, anon;
revoke execute on function public.mr_chat_send(text, text) from public, anon;
revoke execute on function public.mr_chat_list(text, bigint) from public, anon;
grant execute on function public.mr_me(text, text, int, int) to authenticated;
grant execute on function public.mr_profile(uuid) to anon, authenticated;
grant execute on function public.mr_set_frame(text) to authenticated;
grant execute on function public.mr_friend_add(text) to authenticated;
grant execute on function public.mr_friend_answer(uuid, boolean) to authenticated;
grant execute on function public.mr_friends_list() to authenticated;
grant execute on function public.mr_chat_send(text, text) to authenticated;
grant execute on function public.mr_chat_list(text, bigint) to authenticated;
grant execute on function public.mr_pvp_ranking() to anon, authenticated;

select case when count(*) = 0 then 'AMIGOS, PERFIL E CHAT ATIVADOS' else 'ATENCAO, tabela sem protecao: ' || string_agg(tablename, ', ') end as resultado
from pg_tables where schemaname = 'public' and not rowsecurity;

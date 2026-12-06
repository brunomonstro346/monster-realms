-- MONSTER REALMS - AMIGOS, PERFIL E CHAT - PARTE 2 DE 3
-- Rode as 3 partes em ordem. Apague tudo do editor antes de colar.

-- ===== Estatísticas e vezes que chegou ao Mestre (o servidor conta sozinho) =====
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

-- ===== Funções que o jogo usa =====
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

-- atualiza meu perfil (nick, guardião, partidas) e marca online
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

-- pedido de amizade pelo ID (6 letras/números) ou pelo nick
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
    if f.status = 'ok' then return 'Vocês já são amigos.'; end if;
    if f.from_user = me then return 'Pedido já enviado. Aguarde a resposta.'; end if;
    update public.mr_friends set status = 'ok', at = now() where a = f.a and b = f.b;
    return 'Pedido aceito! Agora vocês são amigos.';
  end if;
  if (select count(*) from public.mr_friends where (a = me or b = me)) >= 200 then raise exception 'limite de 200 amigos e pedidos'; end if;
  if (select count(*) from public.mr_friends where from_user = me and at > now() - interval '1 hour') >= 30 then raise exception 'muitos pedidos, tente mais tarde'; end if;
  insert into public.mr_friends(a, b, from_user) values (least(u, me), greatest(u, me), me);
  return 'Pedido de amizade enviado!';
end $$;


-- pedido de amizade direto para o adversário da ranqueada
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
    return 'Agora vocês são amigos!';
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


revoke execute on function public.mr_prof_ensure(uuid) from public, anon, authenticated;
revoke execute on function public.mr_prof_track() from public, anon, authenticated;
revoke execute on function public.mr_pub(public.mr_profiles, uuid) from public, anon, authenticated;
revoke execute on function public.mr_me(text, text, int, int) from public, anon;
revoke execute on function public.mr_profile(uuid) from public;
revoke execute on function public.mr_set_frame(text) from public, anon;
revoke execute on function public.mr_friend_add(text) from public, anon;
revoke execute on function public.mr_friend_answer(uuid, boolean) from public, anon;
revoke execute on function public.mr_friend_add_id(uuid) from public, anon;
grant execute on function public.mr_friend_add_id(uuid) to authenticated;
revoke execute on function public.mr_friends_list() from public, anon;
grant execute on function public.mr_me(text, text, int, int) to authenticated;
grant execute on function public.mr_profile(uuid) to anon, authenticated;
grant execute on function public.mr_set_frame(text) to authenticated;
grant execute on function public.mr_friend_add(text) to authenticated;
grant execute on function public.mr_friend_answer(uuid, boolean) to authenticated;
grant execute on function public.mr_friends_list() to authenticated;

select 'PARTE 2 OK' as resultado;

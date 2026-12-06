-- MONSTER REALMS - AMIGOS, PERFIL E CHAT - PARTE 3 DE 3
-- Rode as 3 partes em ordem. Apague tudo do editor antes de colar.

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
    return json_build_object('ok', false, 'err', 'Mensagem bloqueada: xingamentos e preconceito não são permitidos (aviso ' || (p.strikes + 1) || ' de 3).');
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

-- quem já está no Mestre hoje ganha a contagem e a moldura
insert into public.mr_profiles(user_id, code)
  select u, upper(substr(md5(u::text || random()::text), 1, 6)) from (
    select user_id u from public.mr_rank_decks union select user_id from public.mr_pvp_players) z
  where not exists (select 1 from public.mr_profiles where user_id = z.u)
  on conflict do nothing;
update public.mr_profiles p set mestre_dk = greatest(mestre_dk, 1), best_dk = greatest(best_dk, d.tier)
  from public.mr_rank_decks d where d.user_id = p.user_id and d.tier >= 9;
update public.mr_profiles p set mestre_pv = greatest(mestre_pv, 1), best_pv = greatest(best_pv, d.tier)
  from public.mr_pvp_players d where d.user_id = p.user_id and d.tier >= 9;


revoke execute on function public.mr_room(text, uuid) from public, anon, authenticated;
revoke execute on function public.mr_chat_send(text, text) from public, anon;
revoke execute on function public.mr_chat_list(text, bigint) from public, anon;
grant execute on function public.mr_chat_send(text, text) to authenticated;
grant execute on function public.mr_chat_list(text, bigint) to authenticated;
grant execute on function public.mr_pvp_ranking() to anon, authenticated;

select case when count(*) = 0 then 'AMIGOS, PERFIL E CHAT ATIVADOS' else 'ATENCAO, tabela sem protecao: ' || string_agg(tablename, ', ') end as resultado
from pg_tables where schemaname = 'public' and not rowsecurity;

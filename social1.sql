-- MONSTER REALMS - AMIGOS, PERFIL E CHAT - PARTE 1 DE 3 (rode as 3 em ordem)
-- Supabase > SQL Editor > New query > cole tudo > Run (tradução do Chrome DESLIGADA). Pode rodar de novo sem problema.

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

-- palavras bloqueadas: t = palavra inteira, s = pedaço dentro de qualquer palavra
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
      'áàâãäåéèêëíìîïóòôõöúùûüçñýÿ@4310!$57|€',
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
  -- letras soltas ("p u t a") viram uma palavra só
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


revoke execute on function public.mr_norm(text) from public, anon, authenticated;
revoke execute on function public.mr_bad(text) from public, anon, authenticated;

select 'PARTE 1 OK' as resultado;

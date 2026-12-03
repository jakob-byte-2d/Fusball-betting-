-- Fussball-betting: tabeller og funksjoner for Supabase.
-- Alle kan lese. Alle endringer går gjennom funksjonene under (RPC).
-- Bookmaker-handlinger krever PIN-en, som ligger i en tabell ingen kan lese direkte.

create table if not exists fb_rooms (
  id text primary key,
  team_a text not null default 'Lag 1',
  team_b text not null default 'Lag 2',
  odds_a numeric(6,2) not null default 1.90,
  odds_b numeric(6,2) not null default 1.90,
  goals smallint[] not null default '{}',   -- 0 = mål til lag A, 1 = mål til lag B, i rekkefølge
  open boolean not null default true,
  match_no int not null default 1,
  rev int not null default 0,                -- øker ved hver endring som påvirker oddsen
  updated_at timestamptz not null default now()
);

create table if not exists fb_room_secrets (
  room text primary key references fb_rooms(id) on delete cascade,
  pin text not null
);

create table if not exists fb_players (
  id bigint generated always as identity primary key,
  room text not null references fb_rooms(id) on delete cascade,
  name text not null,
  balance int not null default 1000,
  created_at timestamptz not null default now(),
  unique (room, name)
);

create table if not exists fb_bets (
  id bigint generated always as identity primary key,
  room text not null references fb_rooms(id) on delete cascade,
  match_no int not null,
  player_id bigint not null references fb_players(id) on delete cascade,
  team smallint not null check (team in (0, 1)),
  stake int not null check (stake > 0),
  odds numeric(6,2) not null,
  at_score text not null,
  created_at timestamptz not null default now()
);
create index if not exists fb_bets_room_match on fb_bets (room, match_no);
create index if not exists fb_bets_player on fb_bets (player_id);

alter table fb_rooms enable row level security;
alter table fb_room_secrets enable row level security;
alter table fb_players enable row level security;
alter table fb_bets enable row level security;

drop policy if exists "fb_rooms read" on fb_rooms;
create policy "fb_rooms read" on fb_rooms for select to anon, authenticated using (true);
drop policy if exists "fb_players read" on fb_players;
create policy "fb_players read" on fb_players for select to anon, authenticated using (true);
drop policy if exists "fb_bets read" on fb_bets;
create policy "fb_bets read" on fb_bets for select to anon, authenticated using (true);
-- fb_room_secrets har ingen policy: ingen kan lese eller skrive den direkte.
revoke all on fb_room_secrets from anon, authenticated;

insert into fb_rooms (id) values ('main') on conflict (id) do nothing;

-- Sanntid: endringer sendes til alle som har appen åpen.
do $$ begin
  begin alter publication supabase_realtime add table fb_rooms; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table fb_players; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table fb_bets; exception when duplicate_object then null; end;
end $$;

-- ---------- Oddsmodellen (samme som i appen) ----------

-- Sjansen for at lag A når 10 først fra stillingen a–b når A vinner hvert enkelt mål med sannsynlighet p.
create or replace function fb_win_p(a int, b int, p float8) returns float8
language plpgsql immutable set search_path = public as $$
declare na int := 10 - a; nb int := 10 - b; s float8 := 0; c float8;
begin
  if na <= 0 then return 1; end if;
  if nb <= 0 then return 0; end if;
  for k in 0..nb - 1 loop
    c := 1;
    for i in 1..k loop c := c * (na - 1 + i)::float8 / i; end loop;
    s := s + c * power(p, na) * power(1 - p, k);
  end loop;
  return s;
end $$;

-- Finner sjansen per mål som gir vinnersjansen t ved 0–0.
create or replace function fb_solve_p(t float8) returns float8
language plpgsql immutable set search_path = public as $$
declare lo float8 := 0.001; hi float8 := 0.999; m float8;
begin
  for i in 1..50 loop
    m := (lo + hi) / 2;
    if fb_win_p(0, 0, m) < t then lo := m; else hi := m; end if;
  end loop;
  return (lo + hi) / 2;
end $$;

-- Gjeldende odds for lag A og B i et rom. null = laget kan ikke vinne lenger.
create or replace function fb_live_odds(r fb_rooms) returns numeric[]
language plpgsql stable set search_path = public as $$
declare ia float8 := 1 / r.odds_a::float8; ib float8 := 1 / r.odds_b::float8;
  tot float8 := ia + ib; m float8 := greatest(0, tot - 1); p float8 := fb_solve_p(ia / tot);
  sa int; sb int; pa float8; x float8; res numeric[] := '{}';
begin
  select count(*) filter (where g = 0), count(*) filter (where g = 1) into sa, sb from unnest(r.goals) g;
  pa := fb_win_p(sa, sb, p);
  foreach x in array array[pa, 1 - pa] loop
    if x < 1e-9 then res := res || null::numeric;
    else res := res || least(99, greatest(1.01, round((100 / (x * (1 + m)))::numeric) / 100));
    end if;
  end loop;
  return res;
end $$;

-- ---------- Deltakere ----------

create or replace function fb_join(p_room text, p_name text) returns bigint
language plpgsql security definer set search_path = public as $$
declare n text := left(btrim(coalesce(p_name, '')), 24); pid bigint;
begin
  if n = '' then raise exception 'Skriv inn et navn.'; end if;
  select id into pid from fb_players where room = p_room and name = n;
  if pid is not null then return pid; end if;
  if (select count(*) from fb_players where room = p_room) >= 100 then raise exception 'Det er for mange deltakere.'; end if;
  insert into fb_players (room, name) values (p_room, n) returning id into pid;
  return pid;
end $$;

create or replace function fb_bet(p_room text, p_player bigint, p_team int, p_stake int, p_rev int) returns numeric
language plpgsql security definer set search_path = public as $$
declare r fb_rooms; o numeric[]; bal int; sa int; sb int;
begin
  select * into r from fb_rooms where id = p_room for update;
  if not found then raise exception 'Fant ikke kampen.'; end if;
  select count(*) filter (where g = 0), count(*) filter (where g = 1) into sa, sb from unnest(r.goals) g;
  if sa >= 10 or sb >= 10 then raise exception 'Kampen er over.'; end if;
  if not r.open then raise exception 'Betting er stengt akkurat nå.'; end if;
  if p_rev is distinct from r.rev then raise exception 'Stillingen er endret. Sjekk den nye oddsen og prøv igjen.'; end if;
  if p_team is null or p_team not in (0, 1) then raise exception 'Velg et lag.'; end if;
  if p_stake is null or p_stake < 1 then raise exception 'Skriv inn hvor mye du vil satse.'; end if;
  select balance into bal from fb_players where id = p_player and room = p_room for update;
  if not found then raise exception 'Fant ikke deltakeren. Skriv inn navnet ditt på nytt.'; end if;
  if p_stake > bal then raise exception 'Du har bare % Rambucks.', bal; end if;
  o := fb_live_odds(r);
  if o[p_team + 1] is null then raise exception 'Det laget kan ikke vinne lenger.'; end if;
  update fb_players set balance = balance - p_stake where id = p_player;
  insert into fb_bets (room, match_no, player_id, team, stake, odds, at_score)
    values (p_room, r.match_no, p_player, p_team, p_stake, o[p_team + 1], sa || '–' || sb);
  return o[p_team + 1];
end $$;

-- ---------- Bookmaker ----------

-- Første gang setter den PIN-en. Deretter sjekker den om PIN-en stemmer.
create or replace function fb_claim(p_room text, p_pin text) returns boolean
language plpgsql security definer set search_path = public as $$
declare cur text;
begin
  if length(coalesce(p_pin, '')) < 4 then raise exception 'PIN-en må ha minst 4 tegn.'; end if;
  select pin into cur from fb_room_secrets where room = p_room;
  if cur is null then
    insert into fb_room_secrets (room, pin) values (p_room, p_pin);
    return true;
  end if;
  return cur = p_pin;
end $$;

create or replace function fb_auth(p_room text, p_pin text) returns fb_rooms
language plpgsql security definer set search_path = public as $$
declare r fb_rooms;
begin
  if not exists (select 1 from fb_room_secrets where room = p_room and pin = p_pin) then
    raise exception 'Feil PIN.';
  end if;
  select * into r from fb_rooms where id = p_room for update;
  return r;
end $$;

create or replace function fb_goal(p_room text, p_pin text, p_team int) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin); sa int; sb int;
begin
  if p_team not in (0, 1) then raise exception 'Ugyldig lag.'; end if;
  select count(*) filter (where g = 0), count(*) filter (where g = 1) into sa, sb from unnest(r.goals) g;
  if sa >= 10 or sb >= 10 then raise exception 'Kampen er allerede over.'; end if;
  update fb_rooms set goals = goals || p_team::smallint, rev = rev + 1, updated_at = now() where id = p_room;
end $$;

create or replace function fb_undo(p_room text, p_pin text) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin); n int := coalesce(array_length(r.goals, 1), 0);
begin
  if n = 0 then return; end if;
  update fb_rooms set goals = goals[1:n - 1], rev = rev + 1, updated_at = now() where id = p_room;
end $$;

create or replace function fb_set_open(p_room text, p_pin text, p_open boolean) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin);
begin
  update fb_rooms set open = p_open, rev = rev + 1, updated_at = now() where id = p_room;
end $$;

create or replace function fb_setup(p_room text, p_pin text, p_team_a text, p_team_b text, p_odds_a numeric, p_odds_b numeric) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin);
begin
  if p_odds_a is null or p_odds_b is null or p_odds_a <= 1 or p_odds_b <= 1 or p_odds_a >= 100 or p_odds_b >= 100 then
    raise exception 'Oddsen må være mellom 1,01 og 99.';
  end if;
  if coalesce(array_length(r.goals, 1), 0) > 0 and (round(p_odds_a, 2) <> r.odds_a or round(p_odds_b, 2) <> r.odds_b) then
    raise exception 'Oddsen kan bare endres før første mål.';
  end if;
  update fb_rooms set
    team_a = coalesce(nullif(left(btrim(p_team_a), 24), ''), 'Lag 1'),
    team_b = coalesce(nullif(left(btrim(p_team_b), 24), ''), 'Lag 2'),
    odds_a = round(p_odds_a, 2), odds_b = round(p_odds_b, 2),
    rev = rev + 1, updated_at = now()
  where id = p_room;
end $$;

create or replace function fb_delete_bet(p_room text, p_pin text, p_bet bigint) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin); b fb_bets;
begin
  select * into b from fb_bets where id = p_bet and room = p_room and match_no = r.match_no;
  if not found then raise exception 'Fant ikke bettet.'; end if;
  update fb_players set balance = balance + b.stake where id = b.player_id;
  delete from fb_bets where id = p_bet;
  update fb_rooms set updated_at = now() where id = p_room;
end $$;

-- Avslutter kampen: betaler ut gevinster hvis noen har nådd 10, ellers får alle innsatsen tilbake.
create or replace function fb_new_match(p_room text, p_pin text) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin); sa int; sb int; w int;
begin
  select count(*) filter (where g = 0), count(*) filter (where g = 1) into sa, sb from unnest(r.goals) g;
  w := case when sa >= 10 then 0 when sb >= 10 then 1 else -1 end;
  if w < 0 then
    update fb_players p set balance = p.balance + s.amount
    from (select player_id, sum(stake)::int amount from fb_bets where room = p_room and match_no = r.match_no group by player_id) s
    where p.id = s.player_id;
  else
    update fb_players p set balance = p.balance + s.amount
    from (select player_id, sum(round(stake * odds))::int amount from fb_bets where room = p_room and match_no = r.match_no and team = w group by player_id) s
    where p.id = s.player_id;
  end if;
  update fb_rooms set goals = '{}', open = true, match_no = match_no + 1, rev = rev + 1, updated_at = now() where id = p_room;
end $$;

-- Sletter alle deltakere og bett i rommet. PIN-en beholdes.
create or replace function fb_reset(p_room text, p_pin text) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin);
begin
  delete from fb_bets where room = p_room;
  delete from fb_players where room = p_room;
  update fb_rooms set goals = '{}', open = true, match_no = match_no + 1, rev = rev + 1, updated_at = now() where id = p_room;
end $$;

create or replace function fb_change_pin(p_room text, p_pin text, p_new text) returns void
language plpgsql security definer set search_path = public as $$
declare r fb_rooms := fb_auth(p_room, p_pin);
begin
  if length(coalesce(p_new, '')) < 4 then raise exception 'PIN-en må ha minst 4 tegn.'; end if;
  update fb_room_secrets set pin = p_new where room = p_room;
end $$;

revoke execute on function fb_auth(text, text) from public, anon, authenticated;

-- Nye Supabase-prosjekter gir ikke anon tilgang automatisk, så det gis eksplisitt her.
grant usage on schema public to anon, authenticated;
grant select on fb_rooms, fb_players, fb_bets to anon, authenticated;
grant execute on function
  fb_win_p(int, int, float8), fb_solve_p(float8), fb_live_odds(fb_rooms),
  fb_join(text, text), fb_bet(text, bigint, int, int, int), fb_claim(text, text),
  fb_goal(text, text, int), fb_undo(text, text), fb_set_open(text, text, boolean),
  fb_setup(text, text, text, text, numeric, numeric), fb_delete_bet(text, text, bigint),
  fb_new_match(text, text), fb_reset(text, text), fb_change_pin(text, text, text)
to anon, authenticated;

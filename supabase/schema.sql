-- Fusballbet: tabeller og funksjoner for Supabase (versjon 2: flere kamper samtidig).
-- Hver deltaker har R1 000 (Rambucks) å satse for i hver kamp. Gevinster betales ikke ut og overføres ikke mellom kamper.
-- Kan kjøres på en tom database og på en database med versjon 1.
-- Alle kan lese. Alle endringer går gjennom funksjonene under (RPC).
-- Bookmaker-handlinger krever PIN-en, som ligger i en tabell ingen kan lese direkte.

-- ---------- Tabeller ----------

create table if not exists fb_rooms (
  id text primary key,
  team_a text not null default 'Lag 1',      -- brukes ikke lenger (versjon 1)
  team_b text not null default 'Lag 2',
  odds_a numeric(6,2) not null default 1.90,
  odds_b numeric(6,2) not null default 1.90,
  goals smallint[] not null default '{}',
  open boolean not null default true,
  match_no int not null default 1,
  rev int not null default 0,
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
  balance int not null default 1000,           -- brukes ikke lenger (versjon 1)
  created_at timestamptz not null default now(),
  unique (room, name)
);

create table if not exists fb_matches (
  id bigint generated always as identity primary key,
  room text not null references fb_rooms(id) on delete cascade,
  title text not null default 'Kamp',
  team_a text not null default 'Lag 1',
  team_b text not null default 'Lag 2',
  odds_a numeric(6,2) not null default 1.90,
  odds_b numeric(6,2) not null default 1.90,
  goals smallint[] not null default '{}',     -- 0 = mål til lag 1, 1 = mål til lag 2, i rekkefølge
  open boolean not null default true,         -- betting åpen
  settled boolean not null default false,     -- kampen er avsluttet og gjort opp
  rev int not null default 0,                 -- øker ved hver endring som påvirker oddsen
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  settled_at timestamptz
);
create index if not exists fb_matches_room on fb_matches (room, settled);

create table if not exists fb_bets (
  id bigint generated always as identity primary key,
  room text not null references fb_rooms(id) on delete cascade,
  match_no int,
  player_id bigint not null references fb_players(id) on delete cascade,
  team smallint not null check (team in (0, 1)),
  stake int not null check (stake > 0),
  odds numeric(6,2) not null,
  at_score text not null,
  created_at timestamptz not null default now()
);
alter table fb_bets add column if not exists match_id bigint references fb_matches(id) on delete cascade;
alter table fb_bets alter column match_no drop not null;
create index if not exists fb_bets_match on fb_bets (match_id);
create index if not exists fb_bets_player on fb_bets (player_id);

alter table fb_rooms enable row level security;
alter table fb_room_secrets enable row level security;
alter table fb_players enable row level security;
alter table fb_matches enable row level security;
alter table fb_bets enable row level security;

drop policy if exists "fb_rooms read" on fb_rooms;
create policy "fb_rooms read" on fb_rooms for select to anon, authenticated using (true);
drop policy if exists "fb_players read" on fb_players;
create policy "fb_players read" on fb_players for select to anon, authenticated using (true);
drop policy if exists "fb_matches read" on fb_matches;
create policy "fb_matches read" on fb_matches for select to anon, authenticated using (true);
drop policy if exists "fb_bets read" on fb_bets;
create policy "fb_bets read" on fb_bets for select to anon, authenticated using (true);
-- fb_room_secrets har ingen policy: ingen kan lese eller skrive den direkte.
revoke all on fb_room_secrets from anon, authenticated;

insert into fb_rooms (id) values ('main') on conflict (id) do nothing;

-- Flytt en pågående kamp fra versjon 1 over til fb_matches (bare første gang).
do $$
declare r fb_rooms; mid bigint;
begin
  if not exists (select 1 from fb_matches) then
    for r in select * from fb_rooms loop
      if exists (select 1 from fb_bets where room = r.id and match_no = r.match_no)
         or r.team_a not in ('Rød', 'Lag 1') or r.team_b not in ('Blå', 'Lag 2') then
        insert into fb_matches (room, title, team_a, team_b, odds_a, odds_b, goals, open)
          values (r.id, 'Semifinale 1', r.team_a, r.team_b, r.odds_a, r.odds_b, r.goals, r.open)
          returning id into mid;
        update fb_bets set match_id = mid where room = r.id and match_no = r.match_no and match_id is null;
      end if;
    end loop;
  end if;
end $$;

-- Sanntid: endringer sendes til alle som har appen åpen.
do $$ begin
  begin alter publication supabase_realtime add table fb_rooms; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table fb_players; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table fb_matches; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table fb_bets; exception when duplicate_object then null; end;
end $$;

-- Funksjoner fra versjon 1 som er erstattet.
drop function if exists fb_live_odds(fb_rooms);
drop function if exists fb_bet(text, bigint, int, int, int);
drop function if exists fb_goal(text, text, int);
drop function if exists fb_undo(text, text);
drop function if exists fb_set_open(text, text, boolean);
drop function if exists fb_setup(text, text, text, text, numeric, numeric);
drop function if exists fb_new_match(text, text);

-- ---------- Oddsmodellen (samme som i appen) ----------

-- Sjansen for at lag 1 når 10 først fra stillingen a–b når lag 1 vinner hvert enkelt mål med sannsynlighet p.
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

-- Stillingen [mål lag 1, mål lag 2].
create or replace function fb_score(g smallint[]) returns int[]
language sql immutable set search_path = public as $$
  select array[count(*) filter (where x = 0), count(*) filter (where x = 1)]::int[] from unnest(g) x
$$;

-- Gjeldende odds for lag 1 og 2 i en kamp. null = laget kan ikke vinne lenger.
create or replace function fb_match_odds(m fb_matches) returns numeric[]
language plpgsql stable set search_path = public as $$
declare ia float8 := 1 / m.odds_a::float8; ib float8 := 1 / m.odds_b::float8;
  tot float8 := ia + ib; mg float8 := greatest(0, tot - 1); p float8 := fb_solve_p(ia / tot);
  s int[] := fb_score(m.goals); pa float8; x float8; res numeric[] := '{}';
begin
  pa := fb_win_p(s[1], s[2], p);
  foreach x in array array[pa, 1 - pa] loop
    if x < 1e-9 then res := res || null::numeric;
    else res := res || least(99, greatest(1.01, round((100 / (x * (1 + mg)))::numeric) / 100));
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

-- Budsjettet hver deltaker har i hver kamp.
create or replace function fb_budget() returns int language sql immutable as $$ select 1000 $$;

create or replace function fb_bet(p_room text, p_player bigint, p_match bigint, p_team int, p_stake int, p_rev int) returns numeric
language plpgsql security definer set search_path = public as $$
declare m fb_matches; o numeric[]; used int; s int[];
begin
  select * into m from fb_matches where id = p_match and room = p_room for update;
  if not found or m.settled then raise exception 'Kampen er ikke åpen for betting.'; end if;
  s := fb_score(m.goals);
  if s[1] >= 10 or s[2] >= 10 then raise exception 'Kampen er over.'; end if;
  if not m.open then raise exception 'Betting er stengt for denne kampen akkurat nå.'; end if;
  if p_rev is distinct from m.rev then raise exception 'Oddsen er endret. Sjekk den nye oddsen og prøv igjen.'; end if;
  if p_team is null or p_team not in (0, 1) then raise exception 'Velg et lag.'; end if;
  if p_stake is null or p_stake < 1 then raise exception 'Skriv inn hvor mye du vil satse.'; end if;
  perform 1 from fb_players where id = p_player and room = p_room for update;
  if not found then raise exception 'Fant ikke deltakeren. Skriv inn navnet ditt på nytt.'; end if;
  select coalesce(sum(stake), 0) into used from fb_bets where match_id = p_match and player_id = p_player;
  if used + p_stake > fb_budget() then raise exception 'Du har bare % Rambucks igjen i denne kampen.', fb_budget() - used; end if;
  o := fb_match_odds(m);
  if o[p_team + 1] is null then raise exception 'Det laget kan ikke vinne lenger.'; end if;
  insert into fb_bets (room, match_id, player_id, team, stake, odds, at_score)
    values (p_room, p_match, p_player, p_team, p_stake, o[p_team + 1], s[1] || '–' || s[2]);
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
  select * into r from fb_rooms where id = p_room;
  return r;
end $$;

-- Sjekker PIN og låser kampen.
create or replace function fb_lock_match(p_room text, p_pin text, p_match bigint) returns fb_matches
language plpgsql security definer set search_path = public as $$
declare m fb_matches;
begin
  perform fb_auth(p_room, p_pin);
  select * into m from fb_matches where id = p_match and room = p_room for update;
  if not found then raise exception 'Fant ikke kampen.'; end if;
  if m.settled then raise exception 'Kampen er allerede avsluttet.'; end if;
  return m;
end $$;

-- Oppretter en kamp (p_match = null) eller endrer en. Oddsen kan bare endres før første mål.
create or replace function fb_match_save(p_room text, p_pin text, p_match bigint, p_title text,
  p_team_a text, p_team_b text, p_odds_a numeric, p_odds_b numeric) returns bigint
language plpgsql security definer set search_path = public as $$
declare m fb_matches; mid bigint;
  t text := coalesce(nullif(left(btrim(coalesce(p_title, '')), 40), ''), 'Kamp');
  a text := coalesce(nullif(left(btrim(coalesce(p_team_a, '')), 24), ''), 'Lag 1');
  b text := coalesce(nullif(left(btrim(coalesce(p_team_b, '')), 24), ''), 'Lag 2');
begin
  perform fb_auth(p_room, p_pin);
  if p_odds_a is null or p_odds_b is null or p_odds_a <= 1 or p_odds_b <= 1 or p_odds_a >= 100 or p_odds_b >= 100 then
    raise exception 'Oddsen må være mellom 1,01 og 99.';
  end if;
  if p_match is null then
    if (select count(*) from fb_matches where room = p_room and not settled) >= 8 then
      raise exception 'Det kan være maks 8 kamper samtidig.';
    end if;
    insert into fb_matches (room, title, team_a, team_b, odds_a, odds_b)
      values (p_room, t, a, b, round(p_odds_a, 2), round(p_odds_b, 2)) returning id into mid;
    return mid;
  end if;
  m := fb_lock_match(p_room, p_pin, p_match);
  if coalesce(array_length(m.goals, 1), 0) > 0 and (round(p_odds_a, 2) <> m.odds_a or round(p_odds_b, 2) <> m.odds_b) then
    raise exception 'Oddsen kan bare endres før første mål.';
  end if;
  update fb_matches set title = t, team_a = a, team_b = b, odds_a = round(p_odds_a, 2), odds_b = round(p_odds_b, 2),
    rev = rev + 1, updated_at = now() where id = p_match;
  return p_match;
end $$;

create or replace function fb_goal(p_room text, p_pin text, p_match bigint, p_team int) returns void
language plpgsql security definer set search_path = public as $$
declare m fb_matches := fb_lock_match(p_room, p_pin, p_match); s int[] := fb_score(m.goals);
begin
  if p_team not in (0, 1) then raise exception 'Ugyldig lag.'; end if;
  if s[1] >= 10 or s[2] >= 10 then raise exception 'Kampen er allerede over.'; end if;
  update fb_matches set goals = goals || p_team::smallint, rev = rev + 1, updated_at = now() where id = p_match;
end $$;

create or replace function fb_undo(p_room text, p_pin text, p_match bigint) returns void
language plpgsql security definer set search_path = public as $$
declare m fb_matches := fb_lock_match(p_room, p_pin, p_match); n int := coalesce(array_length(m.goals, 1), 0);
begin
  if n = 0 then return; end if;
  update fb_matches set goals = goals[1:n - 1], rev = rev + 1, updated_at = now() where id = p_match;
end $$;

create or replace function fb_set_open(p_room text, p_pin text, p_match bigint, p_open boolean) returns void
language plpgsql security definer set search_path = public as $$
declare m fb_matches := fb_lock_match(p_room, p_pin, p_match);
begin
  update fb_matches set open = p_open, rev = rev + 1, updated_at = now() where id = p_match;
end $$;

-- Sletter en kamp med alle bettene. Ingen utbetaling: budsjettet gjelder bare den kampen.
create or replace function fb_match_delete(p_room text, p_pin text, p_match bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  delete from fb_matches where id = p_match and room = p_room;
  update fb_rooms set rev = rev + 1, updated_at = now() where id = p_room;
end $$;
drop function if exists fb_settle(text, text, bigint);

create or replace function fb_delete_bet(p_room text, p_pin text, p_bet bigint) returns void
language plpgsql security definer set search_path = public as $$
declare b fb_bets; m fb_matches;
begin
  perform fb_auth(p_room, p_pin);
  select * into b from fb_bets where id = p_bet and room = p_room;
  if not found or b.match_id is null then raise exception 'Fant ikke bettet.'; end if;
  m := fb_lock_match(p_room, p_pin, b.match_id);
  delete from fb_bets where id = p_bet;
  update fb_matches set updated_at = now() where id = m.id;
end $$;

-- Sletter alle kamper, deltakere og bett i rommet. PIN-en beholdes.
create or replace function fb_reset(p_room text, p_pin text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  delete from fb_bets where room = p_room;
  delete from fb_matches where room = p_room;
  delete from fb_players where room = p_room;
  update fb_rooms set rev = rev + 1, updated_at = now() where id = p_room;
end $$;

create or replace function fb_change_pin(p_room text, p_pin text, p_new text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  if length(coalesce(p_new, '')) < 4 then raise exception 'PIN-en må ha minst 4 tegn.'; end if;
  update fb_room_secrets set pin = p_new where room = p_room;
end $$;

-- ---------- Tilganger ----------
-- Nye Supabase-prosjekter gir ikke anon tilgang automatisk, så det gis eksplisitt her.
grant usage on schema public to anon, authenticated;
grant select on fb_rooms, fb_players, fb_matches, fb_bets to anon, authenticated;
revoke execute on function fb_auth(text, text), fb_lock_match(text, text, bigint) from public, anon, authenticated;
grant execute on function
  fb_win_p(int, int, float8), fb_solve_p(float8), fb_score(smallint[]), fb_match_odds(fb_matches),
  fb_join(text, text), fb_bet(text, bigint, bigint, int, int, int), fb_claim(text, text),
  fb_match_save(text, text, bigint, text, text, text, numeric, numeric),
  fb_goal(text, text, bigint, int), fb_undo(text, text, bigint), fb_set_open(text, text, bigint, boolean),
  fb_match_delete(text, text, bigint), fb_budget(), fb_delete_bet(text, text, bigint), fb_reset(text, text), fb_change_pin(text, text, text)
to anon, authenticated;

-- ---------- Versjon 3: én kamp på bordet, resultat-tipping og dynamisk odds ----------
-- Kjøres etter versjon 2 (schema.sql). Kan kjøres flere ganger.

alter table fb_rooms add column if not exists current_match bigint references fb_matches(id) on delete set null;
alter table fb_matches add column if not exists dynamic boolean not null default true;
alter table fb_bets add column if not exists market text not null default 'winner';
alter table fb_bets add column if not exists loser_goals smallint;
do $$ begin
  alter table fb_bets add constraint fb_bets_market_chk
    check (market in ('winner', 'score') and (market = 'winner' or loser_goals between 0 and 9));
exception when duplicate_object then null; end $$;

update fb_rooms r set current_match = (select min(id) from fb_matches m where m.room = r.id and not m.settled)
where current_match is null;

-- Odds fra sannsynlighet: legger på marginen, runder til to desimaler og bruker taket.
create or replace function fb_round_odds(q float8, mg float8, cap numeric) returns numeric
language sql immutable set search_path = public as $$
  select case when q is null or q < 1e-9 then null
    else least(cap, greatest(1.01, round((100 / (q * (1 + mg)))::numeric) / 100)) end
$$;

-- All odds i en kamp, samme modell som i appen:
--   [1] lag 1 vinner, [2] lag 2 vinner,
--   [3 + k]  lag 1 vinner 10–k (k = 0..9),
--   [13 + k] lag 2 vinner, lag 1 har k mål (k = 0..9).
-- Dynamisk odds: pengefordelingen på vinner flytter sannsynligheten litt (mer jo flere som har satset,
-- med tak), og populære resultater får lavere odds (aldri under halvparten).
create or replace function fb_odds_all(m fb_matches) returns numeric[]
language plpgsql stable set search_path = public as $$
declare
  ia float8 := 1 / m.odds_a::float8; ib float8 := 1 / m.odds_b::float8;
  tot float8 := ia + ib; mg float8 := greatest(0, tot - 1); p float8 := fb_solve_p(ia / tot);
  s int[] := fb_score(m.goals); na int := 10 - s[1]; nb int := 10 - s[2];
  pa float8 := fb_win_p(s[1], s[2], p); qa float8 := pa;
  sa float8; sb float8; n int; w float8; sh float8; share float8;
  q float8[] := array_fill(0::float8, array[20]); c float8; j int; tr float8; nr int; lam float8;
  res numeric[]; x record; i int;
begin
  if m.dynamic and pa > 1e-9 and pa < 1 - 1e-9 then
    select coalesce(sum(stake) filter (where team = 0), 0), coalesce(sum(stake) filter (where team = 1), 0), count(distinct player_id)
      into sa, sb, n from fb_bets where match_id = m.id and market = 'winner';
    share := (sa + 200) / (sa + sb + 400);
    w := 0.5 * n / (n + 5.0);
    sh := greatest(-0.5, least(0.5, w * ln(share / (1 - share))));
    qa := 1 / (1 + exp(-(ln(pa / (1 - pa)) + sh)));
  end if;
  res := array[fb_round_odds(qa, mg, 99), fb_round_odds(1 - qa, mg, 99)];

  if s[1] < 10 and s[2] < 10 then
    for k in 0..9 loop
      if k >= s[2] then
        j := k - s[2]; c := 1;
        for t in 1..j loop c := c * (na - 1 + t)::float8 / t; end loop;
        q[k + 1] := c * power(p, na) * power(1 - p, j);
      end if;
      if k >= s[1] then
        j := k - s[1]; c := 1;
        for t in 1..j loop c := c * (nb - 1 + t)::float8 / t; end loop;
        q[11 + k] := c * power(1 - p, nb) * power(p, j);
      end if;
    end loop;
    if pa > 1e-9 and pa < 1 - 1e-9 then
      for i in 1..10 loop q[i] := q[i] * qa / pa; end loop;
      for i in 11..20 loop q[i] := q[i] * (1 - qa) / (1 - pa); end loop;
    end if;
    if m.dynamic then
      select coalesce(sum(stake), 0), count(distinct player_id) into tr, nr
        from fb_bets where match_id = m.id and market = 'score';
      lam := nr / (nr + 5.0);
      for x in select team, loser_goals, sum(stake)::float8 st from fb_bets
               where match_id = m.id and market = 'score' group by team, loser_goals loop
        i := x.team * 10 + x.loser_goals + 1;
        q[i] := q[i] * least(2, 1 + lam * x.st / (tr + 300));
      end loop;
    end if;
  end if;
  for i in 1..20 loop res := res || fb_round_odds(q[i], mg, 200); end loop;
  return res;
end $$;

create or replace function fb_match_odds(m fb_matches) returns numeric[]
language sql stable set search_path = public as $$ select (fb_odds_all(m))[1:2] $$;

drop function if exists fb_bet(text, bigint, bigint, int, int, int);
-- p_market: 'winner' eller 'score'. For 'score' er p_team vinneren og p_k målene til taperen.
-- p_seen: oddsen deltakeren så. Bettet godtas hvis oddsen ikke har falt mer enn 3 %; høyere odds gis uansett.
create or replace function fb_bet(p_room text, p_player bigint, p_match bigint, p_market text, p_team int, p_k int,
  p_stake int, p_rev int, p_seen numeric) returns numeric
language plpgsql security definer set search_path = public as $$
declare m fb_matches; o numeric[]; cur numeric; used int; s int[];
begin
  select * into m from fb_matches where id = p_match and room = p_room for update;
  if not found or m.settled then raise exception 'Kampen er ikke åpen for betting.'; end if;
  s := fb_score(m.goals);
  if s[1] >= 10 or s[2] >= 10 then raise exception 'Kampen er over.'; end if;
  if not m.open then raise exception 'Betting er stengt for denne kampen akkurat nå.'; end if;
  if p_rev is distinct from m.rev then raise exception 'Stillingen eller oddsen er endret. Sjekk og prøv igjen.'; end if;
  if p_market is null or p_market not in ('winner', 'score') then raise exception 'Ugyldig spill.'; end if;
  if p_team is null or p_team not in (0, 1) then raise exception 'Velg et lag.'; end if;
  if p_market = 'score' and (p_k is null or p_k < 0 or p_k > 9) then raise exception 'Velg et resultat.'; end if;
  if p_stake is null or p_stake < 1 then raise exception 'Skriv inn hvor mye du vil satse.'; end if;
  perform 1 from fb_players where id = p_player and room = p_room for update;
  if not found then raise exception 'Fant ikke deltakeren. Skriv inn navnet ditt på nytt.'; end if;
  select coalesce(sum(stake), 0) into used from fb_bets where match_id = p_match and player_id = p_player;
  if used + p_stake > fb_budget() then raise exception 'Du har bare % Rambucks igjen i denne kampen.', fb_budget() - used; end if;
  o := fb_odds_all(m);
  cur := case when p_market = 'winner' then o[p_team + 1] else o[3 + p_team * 10 + p_k] end;
  if cur is null then raise exception 'Det utfallet er ikke mulig lenger.'; end if;
  if p_seen is not null and cur < p_seen * 0.97 then
    raise exception 'Oddsen har endret seg til %. Sjekk og prøv igjen.', replace(to_char(cur, 'FM990.00'), '.', ',');
  end if;
  insert into fb_bets (room, match_id, player_id, market, team, loser_goals, stake, odds, at_score)
    values (p_room, p_match, p_player, p_market, p_team, case when p_market = 'score' then p_k end,
            p_stake, cur, s[1] || '–' || s[2]);
  return cur;
end $$;

-- Velger kampen som spilles nå ("På bordet nå").
create or replace function fb_set_current(p_room text, p_pin text, p_match bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  if p_match is not null and not exists (select 1 from fb_matches where id = p_match and room = p_room) then
    raise exception 'Fant ikke kampen.';
  end if;
  update fb_rooms set current_match = p_match, rev = rev + 1, updated_at = now() where id = p_room;
end $$;

create or replace function fb_set_dynamic(p_room text, p_pin text, p_match bigint, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare m fb_matches := fb_lock_match(p_room, p_pin, p_match);
begin
  update fb_matches set dynamic = p_on, rev = rev + 1, updated_at = now() where id = p_match;
end $$;

-- Mål kan bare registreres på kampen som er på bordet.
create or replace function fb_goal(p_room text, p_pin text, p_match bigint, p_team int) returns void
language plpgsql security definer set search_path = public as $$
declare m fb_matches := fb_lock_match(p_room, p_pin, p_match); s int[] := fb_score(m.goals);
begin
  if p_team not in (0, 1) then raise exception 'Ugyldig lag.'; end if;
  if (select current_match from fb_rooms where id = p_room) is distinct from p_match then
    raise exception 'Sett kampen «På bordet nå» før du registrerer mål.';
  end if;
  if s[1] >= 10 or s[2] >= 10 then raise exception 'Kampen er allerede over.'; end if;
  update fb_matches set goals = goals || p_team::smallint, rev = rev + 1, updated_at = now() where id = p_match;
end $$;

-- Som før, men første kamp som opprettes blir satt på bordet.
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
    update fb_rooms set current_match = mid, updated_at = now() where id = p_room and current_match is null;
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

grant execute on function
  fb_round_odds(float8, float8, numeric), fb_odds_all(fb_matches), fb_match_odds(fb_matches),
  fb_bet(text, bigint, bigint, text, int, int, int, int, numeric),
  fb_set_current(text, text, bigint), fb_set_dynamic(text, text, bigint, boolean),
  fb_goal(text, text, bigint, int), fb_match_save(text, text, bigint, text, text, text, numeric, numeric)
to anon, authenticated;

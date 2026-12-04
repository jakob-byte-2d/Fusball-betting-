-- ---------- Versjon 6: deltakeren er låst til mobilen ----------
-- Hver deltaker får en hemmelig nøkkel som bare ligger på mobilen der hen meldte seg på.
-- Bett krever nøkkelen, og et navn som er i bruk kan ikke tas av andre.
-- Bookmakeren kan frigjøre et navn (f.eks. ved ny mobil); da kan navnet tas på nytt én gang.
-- Deltakere fra før versjon 6 har ingen nøkkel; mobilen som allerede er logget inn som dem, får en automatisk.
-- Kjøres etter v5.sql. Kan kjøres flere ganger.

-- Nøklene ligger i en egen tabell uten tilgang for appen (ikke lesbar, ikke i sanntid).
create table if not exists fb_player_secrets (
  player_id bigint primary key references fb_players(id) on delete cascade,
  token text                                   -- null = frigjort av bookmakeren, kan tas på nytt
);
alter table fb_player_secrets enable row level security;
revoke all on fb_player_secrets from anon, authenticated;

-- Ny påmelding. Svarer med {id, token}.
create or replace function fb_join2(p_room text, p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare n text := left(btrim(coalesce(p_name, '')), 24); pid bigint; tok text := gen_random_uuid()::text; sec fb_player_secrets;
begin
  if n = '' then raise exception 'Skriv inn et navn.'; end if;
  select id into pid from fb_players where room = p_room and lower(name) = lower(n) for update;
  if pid is not null then
    select * into sec from fb_player_secrets where player_id = pid for update;
    if found and sec.token is null then
      update fb_player_secrets set token = tok where player_id = pid;
      return jsonb_build_object('id', pid, 'token', tok);
    end if;
    raise exception 'Navnet «%» er allerede i bruk. Velg et annet navn, eller be bookmakeren frigjøre det.', n;
  end if;
  if (select count(*) from fb_players where room = p_room) >= 100 then raise exception 'Det er for mange deltakere.'; end if;
  insert into fb_players (room, name) values (p_room, n) returning id into pid;
  insert into fb_player_secrets (player_id, token) values (pid, tok);
  return jsonb_build_object('id', pid, 'token', tok);
end $$;

-- Mobil som var logget inn før versjon 6: får nøkkel til sin deltaker hvis ingen andre har den.
create or replace function fb_adopt(p_room text, p_player bigint) returns text
language plpgsql security definer set search_path = public as $$
declare tok text := gen_random_uuid()::text;
begin
  perform 1 from fb_players where id = p_player and room = p_room for update;
  if not found then raise exception 'Fant ikke deltakeren.'; end if;
  if exists (select 1 from fb_player_secrets where player_id = p_player) then
    raise exception 'Deltakeren er allerede i bruk på en annen mobil.';
  end if;
  insert into fb_player_secrets (player_id, token) values (p_player, tok);
  return tok;
end $$;

-- Bookmakeren frigjør et navn, så det kan tas på nytt (f.eks. på en ny mobil).
create or replace function fb_release_player(p_room text, p_pin text, p_player bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  if not exists (select 1 from fb_players where id = p_player and room = p_room) then raise exception 'Fant ikke deltakeren.'; end if;
  insert into fb_player_secrets (player_id, token) values (p_player, null)
    on conflict (player_id) do update set token = null;
end $$;

-- Bett med nøkkel. Svarer med {id, odds, delay} som før.
create or replace function fb_place_bet(p_room text, p_player bigint, p_token text, p_match bigint, p_market text, p_team int, p_k int,
  p_stake int, p_rev int, p_seen numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m fb_matches; r fb_rooms; o numeric[]; cur numeric; used int; s int[]; d int; bid bigint;
begin
  if p_token is null or not exists (select 1 from fb_player_secrets where player_id = p_player and token = p_token) then
    raise exception 'Denne mobilen er ikke logget inn som deltakeren. Last siden på nytt.';
  end if;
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
  select coalesce(sum(stake), 0) into used from fb_bets where match_id = p_match and player_id = p_player and not void;
  if used + p_stake > fb_budget() then raise exception 'Du har bare % Rambucks igjen i denne kampen.', fb_budget() - used; end if;
  o := fb_odds_all(m);
  cur := case when p_market = 'winner' then o[p_team + 1] else o[3 + p_team * 10 + p_k] end;
  if cur is null then raise exception 'Det utfallet er ikke mulig lenger.'; end if;
  if p_seen is not null and cur < p_seen * 0.97 then
    raise exception 'Oddsen har endret seg til %. Sjekk og prøv igjen.', replace(to_char(cur, 'FM990.00'), '.', ',');
  end if;
  select * into r from fb_rooms where id = p_room;
  d := case when r.current_match = p_match then coalesce(r.bet_delay, 0) else 0 end;
  insert into fb_bets (room, match_id, player_id, market, team, loser_goals, stake, odds, at_score, delay_s)
    values (p_room, p_match, p_player, p_market, p_team, case when p_market = 'score' then p_k end,
            p_stake, cur, s[1] || '–' || s[2], d)
    returning id into bid;
  return jsonb_build_object('id', bid, 'odds', cur, 'delay', d);
end $$;

-- Gamle varianter uten nøkkel brukes bare av en utdatert versjon av appen.
create or replace function fb_place_bet(p_room text, p_player bigint, p_match bigint, p_market text, p_team int, p_k int,
  p_stake int, p_rev int, p_seen numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  raise exception 'Appen er oppdatert. Last siden på nytt og prøv igjen.';
end $$;

create or replace function fb_join(p_room text, p_name text) returns bigint
language plpgsql security definer set search_path = public as $$
begin
  raise exception 'Appen er oppdatert. Last siden på nytt og prøv igjen.';
end $$;

grant execute on function
  fb_join2(text, text), fb_adopt(text, bigint), fb_release_player(text, text, bigint),
  fb_place_bet(text, bigint, text, bigint, text, int, int, int, int, numeric)
to anon, authenticated;

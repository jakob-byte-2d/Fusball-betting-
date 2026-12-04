-- ---------- Versjon 4: forsinkelse på live-bett ----------
-- Bett på kampen som er «På bordet nå» venter i bet_delay sekunder (standard 5).
-- Registreres et mål mens et bett venter, annulleres bettet (void) og innsatsen er tilbake i budsjettet.
-- Kjøres etter v3.sql. Kan kjøres flere ganger.

alter table fb_rooms add column if not exists bet_delay smallint not null default 5;
do $$ begin
  alter table fb_rooms add constraint fb_rooms_delay_chk check (bet_delay between 0 and 30);
exception when duplicate_object then null; end $$;
alter table fb_bets add column if not exists void boolean not null default false;
alter table fb_bets add column if not exists delay_s smallint not null default 0;

-- Som i v3, men annullerte bett teller ikke.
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
      into sa, sb, n from fb_bets where match_id = m.id and market = 'winner' and not void;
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
        from fb_bets where match_id = m.id and market = 'score' and not void;
      lam := nr / (nr + 5.0);
      for x in select team, loser_goals, sum(stake)::float8 st from fb_bets
               where match_id = m.id and market = 'score' and not void group by team, loser_goals loop
        i := x.team * 10 + x.loser_goals + 1;
        q[i] := q[i] * least(2, 1 + lam * x.st / (tr + 300));
      end loop;
    end if;
  end if;
  for i in 1..20 loop res := res || fb_round_odds(q[i], mg, 200); end loop;
  return res;
end $$;

-- Legger inn et bett. Svarer med {id, odds, delay}: delay er sekundene bettet venter før det er bekreftet.
create or replace function fb_place_bet(p_room text, p_player bigint, p_match bigint, p_market text, p_team int, p_k int,
  p_stake int, p_rev int, p_seen numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m fb_matches; r fb_rooms; o numeric[]; cur numeric; used int; s int[]; d int; bid bigint;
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

-- Den gamle funksjonen brukes bare av en utdatert versjon av appen.
create or replace function fb_bet(p_room text, p_player bigint, p_match bigint, p_market text, p_team int, p_k int,
  p_stake int, p_rev int, p_seen numeric) returns numeric
language plpgsql security definer set search_path = public as $$
begin
  raise exception 'Appen er oppdatert. Last siden på nytt og prøv igjen.';
end $$;

-- Mål: annullerer bett som fortsatt venter på bekreftelse, og registrerer målet.
create or replace function fb_goal(p_room text, p_pin text, p_match bigint, p_team int) returns void
language plpgsql security definer set search_path = public as $$
declare m fb_matches := fb_lock_match(p_room, p_pin, p_match); s int[] := fb_score(m.goals);
begin
  if p_team not in (0, 1) then raise exception 'Ugyldig lag.'; end if;
  if (select current_match from fb_rooms where id = p_room) is distinct from p_match then
    raise exception 'Sett kampen «På bordet nå» før du registrerer mål.';
  end if;
  if s[1] >= 10 or s[2] >= 10 then raise exception 'Kampen er allerede over.'; end if;
  update fb_bets set void = true
    where match_id = p_match and not void and delay_s > 0 and created_at > now() - make_interval(secs => delay_s);
  update fb_matches set goals = goals || p_team::smallint, rev = rev + 1, updated_at = now() where id = p_match;
end $$;

create or replace function fb_set_delay(p_room text, p_pin text, p_secs int) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform fb_auth(p_room, p_pin);
  if p_secs is null or p_secs < 0 or p_secs > 30 then raise exception 'Forsinkelsen må være mellom 0 og 30 sekunder.'; end if;
  update fb_rooms set bet_delay = p_secs, updated_at = now() where id = p_room;
end $$;

grant execute on function
  fb_odds_all(fb_matches), fb_place_bet(text, bigint, bigint, text, int, int, int, int, numeric),
  fb_bet(text, bigint, bigint, text, int, int, int, int, numeric),
  fb_goal(text, text, bigint, int), fb_set_delay(text, text, int)
to anon, authenticated;

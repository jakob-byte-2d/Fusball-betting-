-- ---------- Versjon 5: usikkerhet om lagstyrken (dagsform) og tak 100 på resultat-odds ----------
-- I stedet for én fast sannsynlighet per mål tar modellen et snitt over sju mulige styrkeforhold
-- rundt det utgangsoddsen sier (spredning 0,5 på logit-skala, Gauss–Hermite-vekter).
-- Utgangsoddsen for vinner treffes fortsatt nøyaktig ved 0–0. Under kampen vektes styrkeforholdene
-- etter stillingen, så modellen lærer hvilket lag som er i form. Store sifre får lavere odds.
-- Kjøres etter v4.sql. Kan kjøres flere ganger. Må være lik oddsAll i index.html.

create or replace function fb_odds_all(m fb_matches) returns numeric[]
language plpgsql stable set search_path = public as $$
declare
  z float8[] := array[-2.651961356835233, -1.673551628767471, -0.8162878828589647, 0,
                       0.8162878828589647, 1.673551628767471, 2.651961356835233];
  wt float8[] := array[0.0009717812450995192, 0.05451558281912703, 0.4256072526101278, 0.8102646175568073,
                        0.4256072526101278, 0.05451558281912703, 0.0009717812450995192];
  sd float8 := 0.5; k2 float8 := sqrt(2::float8) * 0.5; rp float8 := sqrt(pi());
  ia float8 := 1 / m.odds_a::float8; ib float8 := 1 / m.odds_b::float8;
  tot float8 := ia + ib; mg float8 := greatest(0, tot - 1); t0 float8 := ia / tot;
  s int[] := fb_score(m.goals); na int := 10 - s[1]; nb int := 10 - s[2];
  lo float8 := -8; hi float8 := 8; cc float8; acc float8;
  pp float8[] := array_fill(0::float8, array[7]); pw float8[] := array_fill(0::float8, array[7]); wsum float8 := 0;
  pa float8 := 0; qa float8;
  sa float8; sb float8; n int; w float8; sh float8; share float8;
  q float8[] := array_fill(0::float8, array[20]); c float8; j int; tr float8; nr int; lam float8;
  res numeric[]; x record; i int;
begin
  -- Finn midtpunktet slik at snittet gir lag 1 vinnersjansen utgangsoddsen sier.
  for it in 1..50 loop
    cc := (lo + hi) / 2; acc := 0;
    for i in 1..7 loop acc := acc + wt[i] / rp * fb_win_p(0, 0, 1 / (1 + exp(-(cc + k2 * z[i])))); end loop;
    if acc < t0 then lo := cc; else hi := cc; end if;
  end loop;
  cc := (lo + hi) / 2;
  -- Vekt hvert styrkeforhold etter stillingen så langt.
  for i in 1..7 loop
    pp[i] := 1 / (1 + exp(-(cc + k2 * z[i])));
    pw[i] := wt[i] * power(pp[i], s[1]) * power(1 - pp[i], s[2]);
    wsum := wsum + pw[i];
  end loop;
  for i in 1..7 loop pw[i] := pw[i] / wsum; pa := pa + pw[i] * fb_win_p(s[1], s[2], pp[i]); end loop;
  qa := pa;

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
        for i in 1..7 loop q[k + 1] := q[k + 1] + pw[i] * c * power(pp[i], na) * power(1 - pp[i], j); end loop;
      end if;
      if k >= s[1] then
        j := k - s[1]; c := 1;
        for t in 1..j loop c := c * (nb - 1 + t)::float8 / t; end loop;
        for i in 1..7 loop q[11 + k] := q[11 + k] + pw[i] * c * power(1 - pp[i], nb) * power(pp[i], j); end loop;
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
  for i in 1..20 loop res := res || fb_round_odds(q[i], mg, 100); end loop;
  return res;
end $$;

grant execute on function fb_odds_all(fb_matches) to anon, authenticated;

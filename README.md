# Fusballbet

*sustainable betting* – en enkel betting-app for fussball (første til 10). Det spilles med Rambucks (R med to streker), ikke ekte penger.

Det spilles én kamp om gangen («På bordet nå»), men det kan satses på neste kamp på forhånd. Alle har R1 000 å satse for i hver kamp; gevinster betales ikke ut og overføres ikke mellom kamper. «Stilling» viser gevinst eller tap for alle deltakerne i ferdige kamper (1 000 per kamp er trukket fra, så den som ikke har tippet, står på 0), og hvor mye hver har i spill i kamper som ikke er ferdige. Listen kan også vises per kamp: ferdige kamper sorteres på gevinst eller tap, og kamper som ikke er ferdige viser innsats og mulig utbetaling.

- **Vinner** og **Resultat** (eksakt sluttresultat, f.eks. 10–8). Første til 10 vinner.
- **Dynamisk odds:** pengefordelingen flytter oddsen moderat (mer jo flere som har satset), og populære resultater får lavere odds (maks halvering). Kan slås av per kamp.
- **Forsinkelse på live-bett:** bett på kampen som er på bordet bekreftes etter 5 sekunder (kan endres i bookmaker-modus). Registreres et mål før det, annulleres bettet og innsatsen er tilbake.
- **Storskjerm:** åpne lenken med `#skjerm` på en laptop. Viser kampen på bordet, siste bett, stilling og QR-kode, med popup ved nye bett og «MÅL!» med lyd.

- **Deltakere** åpner lenken på sin egen mobil, skriver inn navnet sitt og får 1 000 Rambucks å satse for i hver kamp. Navnet låses til mobilen; bookmakeren kan frigjøre det ved bytte av mobil, eller slette deltakeren.
- **Bookmakeren** åpner lenken med `#bookmaker` på slutten, velger en PIN første gang og har bookmaker-modusen på den mobilen etter det. Der opprettes kampene med lag og utgangsodds, og mål registreres per kamp.

## Slik justeres oddsen

Modellen regner med at dagsformen varierer: den tar et snitt over flere mulige styrkeforhold rundt utgangsoddsen, og lærer av stillingen underveis. Vinner-oddsen ved 0–0 er den bookmakeren setter, mens store sifre (f.eks. 10–1) får mer realistisk odds. Resultat-odds har tak på 100.

Fra utgangsoddsen regner appen ut hvor stor sjanse hvert lag har til å vinne et enkelt mål. Etter hvert mål regner den ut den eksakte sjansen for å nå 10 først fra stillingen, og legger på samme margin som utgangsoddsen hadde. Oddsen låses når et bett legges inn, og serveren regner den ut på nytt, så ingen kan satse på gammel odds.

## Filer

- `index.html` – hele appen
- `config.js` – Supabase-adresse og publiserbar nøkkel
- `supabase/schema.sql` – tabeller, tilgangsregler og funksjoner, versjon 2 (kjøres i Supabase)
- `supabase/v3.sql` – versjon 3: kamp på bordet, resultat-tipping og dynamisk odds (kjøres etter schema.sql)
- `supabase/v4.sql` – versjon 4: forsinkelse på live-bett (kjøres etter v3.sql)
- `supabase/v5.sql` – versjon 5: usikkerhet om lagstyrken og tak 100 på resultat-odds (kjøres etter v4.sql)
- `supabase/v6.sql` – versjon 6: deltakeren er låst til mobilen (kjøres etter v5.sql)
- `supabase/v7.sql` – versjon 7: bookmakeren kan slette deltakere (kjøres etter v6.sql)

## Oppsett

1. Kjør `supabase/schema.sql`, `supabase/v3.sql`, `supabase/v4.sql`, `supabase/v5.sql`, `supabase/v6.sql` og `supabase/v7.sql` i den rekkefølgen i Supabase-prosjektet.
2. Fyll inn `url` og `key` (publiserbar nøkkel) i `config.js`.
3. Slå på GitHub Pages for repoet (Settings → Pages → Deploy from a branch → `main`, `/ (root)`).

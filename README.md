# Fusballbet

*sustainable betting* – en enkel betting-app for fussball (første til 10). Det spilles med Rambucks (R med to streker), ikke ekte penger.

Flere kamper kan være åpne samtidig. Alle har R1 000 å satse for i hver kamp; gevinster betales ikke ut og overføres ikke mellom kamper. Stillingen summerer resultatene i ferdige kamper.

- **Deltakere** åpner lenken på sin egen mobil, skriver inn navnet sitt og får 1 000 Rambucks å satse for i hver kamp.
- **Bookmakeren** åpner lenken med `#bookmaker` på slutten, velger en PIN første gang og har bookmaker-modusen på den mobilen etter det. Der opprettes kampene med lag og utgangsodds, og mål registreres per kamp.

## Slik justeres oddsen

Fra utgangsoddsen regner appen ut hvor stor sjanse hvert lag har til å vinne et enkelt mål. Etter hvert mål regner den ut den eksakte sjansen for å nå 10 først fra stillingen, og legger på samme margin som utgangsoddsen hadde. Oddsen låses når et bett legges inn, og serveren regner den ut på nytt, så ingen kan satse på gammel odds.

## Filer

- `index.html` – hele appen
- `config.js` – Supabase-adresse og publiserbar nøkkel
- `supabase/schema.sql` – tabeller, tilgangsregler og funksjoner (kjøres i Supabase)

## Oppsett

1. Kjør `supabase/schema.sql` i Supabase-prosjektet.
2. Fyll inn `url` og `key` (publiserbar nøkkel) i `config.js`.
3. Slå på GitHub Pages for repoet (Settings → Pages → Deploy from a branch → `main`, `/ (root)`).

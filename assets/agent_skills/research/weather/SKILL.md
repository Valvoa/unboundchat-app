---
name: weather
description: "Use when asked about weather, wind, waves or forecasts."
version: 0.1.0
author: UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Weather, Forecast, Wind, Marine, Open-Meteo]
    related_skills: [web-research]
  unboundchat:
    source: unboundchat
---

# Weather

Answer weather, wind and sea-state questions from dated forecast data:
Open-Meteo's free JSON APIs (no account or key) for the numbers, and the
national weather service's text forecast and warnings where local effects
matter. Search snippets and map sites are not forecasts.

## When to Use

- "Will it rain tomorrow?", "weekly forecast", "how windy is it at…",
  temperature, UV, snow.
- Wind and sea questions: bura, jugo, maestral, mistral, gusts, waves,
  "will the ferry run", sailing, diving or hiking conditions.
- Anything from now up to 16 days ahead. For past weather, say that this
  skill covers forecasts and use `web-research`.

## Procedure

1. **Pin the place and the day.** Today's date and time zone are in the
   "Conversation started" line of the system prompt; resolve "tomorrow" or
   "on Sunday" from it. Take the place from the question or the chat so far
   (a ferry route, a harbour, an earlier city). If nothing names a place, ask
   with `clarify`; do not guess where the user is.
2. **Geocode the place** with `web_extract` on
   `https://geocoding-api.open-meteo.com/v1/search?name=Prizna&count=5&language=en&format=json`.
   Pick the result whose `country` and `admin1` fit; note `latitude`,
   `longitude` and `timezone`. For a sea route, use a point on the water
   between the two ports rather than a town on land.
3. **Fetch the forecast** with `web_extract`, one call with every URL you
   need (up to 5 URLs per call):
   - Hourly, next 3 days (wind in knots for sea questions; drop
     `wind_speed_unit=kn` for km/h):
     `https://api.open-meteo.com/v1/forecast?latitude=44.61&longitude=14.95&hourly=temperature_2m,precipitation_probability,precipitation,weather_code,wind_speed_10m,wind_direction_10m,wind_gusts_10m&wind_speed_unit=kn&timezone=auto&forecast_days=3`
   - Daily, a week or more:
     `https://api.open-meteo.com/v1/forecast?latitude=43.27&longitude=16.65&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_sum,precipitation_probability_max,wind_speed_10m_max,wind_gusts_10m_max,wind_direction_10m_dominant&timezone=auto&forecast_days=7`
   - Waves (the point must be on the sea; a land point returns nulls):
     `https://marine-api.open-meteo.com/v1/marine?latitude=44.62&longitude=14.93&hourly=wave_height,wave_direction,wind_wave_height&timezone=auto&forecast_days=3`

   Keep `timezone=auto` so `time` values are local. Done when the first
   entry of `hourly.time` or `daily.time` is today; if it is not, you have
   the wrong URL or place.
4. **Add the official forecast for local winds.** Models on a grid of a few
   kilometres often underestimate gusts where mountains meet the sea (bura
   under Velebit, at Senj or on the Pag bridge; mistral in the Rhône
   valley). For those questions also read the national service's text
   forecast and warnings, and check the issue date and time printed at the
   top against today. For the Croatian Adriatic, DHMZ publishes plain HTML
   issued twice a day:
   `https://meteo.hr/prognoze.php?section=prognoze_specp&param=jadran`
   (nautical forecast and warning) and
   `https://meteo.hr/prognoze.php?section=prognoze_specp&param=pomorci`
   (NAVTEX, with a "valid until" time). When the official text and the
   model disagree about strength, report both and lean on the official
   warning for safety decisions.
5. **Read the numbers.** Units are in `hourly_units` / `daily_units`.
   Wind direction is where the wind comes FROM, in degrees: bura is
   north-east (about 20–80°), jugo south-east (about 100–160°), maestral
   north-west. Gusts matter more than mean wind for ferries, bridges and
   small boats. `weather_code` is WMO: 0 clear, 1–3 partly cloudy to
   overcast, 45/48 fog, 51–67 drizzle and rain, 71–77 snow, 80–82 showers,
   95–99 thunderstorm.
6. **Answer.** Lead with the day asked and the direct answer ("Tomorrow,
   Thursday 1 October: light bura in the morning, gusts to 10 kn; the DHMZ
   warning for tonight says gusts 35–40 kn under Velebit"). Give local times,
   name the sources with their issue time, and for "will the ferry run" say
   that the operator decides and link its status page if you know it from
   this chat or a tool result. Never state a cancellation threshold as fact.

## Pitfalls

- **Answering from search snippets.** Search results for forecasts are
  often days old. Only a forecast you fetched in this turn, with today in
  its dates or issue line, counts.
- **Map and app sites.** Windy, Ventusky and similar sites draw everything
  with JavaScript; `web_extract` reports `status: empty` for such pages.
  Do not retry them or open them in the browser to read numbers; use the
  API above.
- **Old pages.** A warning or forecast page without today's issue date is
  history; say so rather than presenting it as the forecast.
- **Wrong place.** Geocoding returns namesakes in other countries; check
  `country` before using the coordinates.
- **Over-long hourly requests.** Ask only for the days and variables you
  need; 3 days hourly or 16 days daily fits one page.

## Verification

- [ ] The forecast dates include the day the user asked about.
- [ ] Every number comes from a response fetched in this turn.
- [ ] Wind is given with direction, mean and gusts, in the user's units.
- [ ] Official warnings for the area are mentioned when they exist.
- [ ] Sources are named with their issue time.

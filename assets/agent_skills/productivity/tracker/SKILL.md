---
name: tracker
description: "Use when logging meals, spending, habits or other records."
version: 0.1.0
author: UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Tracking, Logging, Expenses, Habits, Nutrition, CSV]
    related_skills: [data-analysis, xlsx]
  unboundchat:
    source: unboundchat
---

# Tracker

Keep the user's personal logs — meals, expenses, workouts, habits, mood,
weight, anything they count — as CSV files in Home, one file per category,
and answer questions about them with computed totals, averages and trends. It
replaces the old Tracker persona and its record tools. `scripts/tracker.js`
appends rows safely and does the aggregation.

## When to Use

- "I had oatmeal and coffee for breakfast", "spent 23.40 on groceries",
  "ran 5k in 28 minutes", "meditated today", "mood 3/5".
- "How much did I spend on food this month?", "average calories last week",
  "what's my meditation streak?", "show my weight trend".
- Don't use for: to-dos and reminders (`tasks`, `reminder`), or facts about
  the user that belong in memory (a diet preference is memory; each meal is a
  tracker row).

## Files

`/home/trackers/<category>.csv`, header row first, one record per row, ISO
dates (`YYYY-MM-DD`), plain numbers (dot decimal, no currency symbols or
thousands separators), units in their own column or in the column name.
Standard headers (also in `templates/`):

| Category | Columns |
|---|---|
| expenses | date, amount, currency, category, merchant, note |
| meals | date, time, meal, food, quantity, unit, calories, protein_g, note |
| habits | date, habit, done, value, unit, note |
| workouts | date, activity, duration_min, distance_km, sets, reps, weight_kg, note |
| mood | date, time, mood_1_5, energy_1_5, note |
| weight | date, time, weight, unit, note |

A new kind of log gets its own file (`/home/trackers/sleep.csv`) with a header
agreed with the user the first time. Keep the category list short; prefer a
column (e.g. `category` in expenses) over a new file.

## How to Run

Load the helper with `skill_view(name='tracker',
file_path='scripts/tracker.js')`, put its source at the top of the
`execute_code` source, then:

```js
// <contents of scripts/tracker.js>
await Tracker.append('expenses', {date: '2026-09-27', amount: 23.4,
    currency: 'EUR', category: 'groceries', merchant: 'Lidl'});
const rows = await Tracker.load('expenses');
console.log(Tracker.markdown(Tracker.summarize(
    Tracker.between(rows, '2026-09-01', '2026-09-30'),
    {by: 'month', value: 'amount', group: 'category'})));
```

`append` rejects unknown columns and non-ISO dates, so a typo can't create a
silent new column.

## Procedure

### Logging

1. **Parse the message into rows.** One row per item ("oatmeal and coffee" is
   two meal rows). Resolve relative dates ("yesterday", "last Friday") to ISO
   dates in the user's timezone. Use the user's usual currency and units (keep
   them in memory once known); if a required value is genuinely missing (an
   amount), ask briefly — don't invent it. Estimates (calories) are allowed
   when the user wants them; mark them `est.` in `note`.
2. **Append** with `Tracker.append` in one `execute_code` call.
3. **Confirm in one line**: what was logged, plus one useful running figure
   ("Logged 23.40 EUR groceries — 312.80 on food this month"). No lectures.

### Reporting

1. Load, filter the period, and compute with `Tracker.summarize` (by `day`,
   `week`, `month`, `year` or `all`; `value` = the numeric column; optional
   `group`), or `Tracker.streak` for habits. For anything more complex, load
   `data-analysis`.
2. Answer with the number first, then a small table; mention gaps (days with
   no entries) and outliers rather than hiding them.
3. For charts, share a CSV or an Excel export (see `xlsx`); for recurring
   reports, offer a `cronjob` that runs this report weekly.

## Pitfalls

- **Editing history.** Corrections: `read_file` the CSV, fix the one row with
  `patch`, and say what changed. Never rewrite the whole file from memory.
- **Mixed currencies/units** in one column can't be summed; convert with a
  stated rate or report per currency.
- **Duplicate logging.** If the user repeats an entry that already exists for
  the same date, ask whether it is a second one.
- **Records in memory.** Don't put individual records in `memory`; memory is
  for durable facts (currency, calorie goal), the CSV is for data.
- **Privacy.** These files are personal; don't paste their contents into
  other chats' outputs or shared documents unless asked.

## Verification

- [ ] Each logged item is a row with an ISO date in the right file.
- [ ] Totals in answers were computed by `execute_code` from the file.
- [ ] Confirmations are one line.

# Bundled admin fonts

The production build uses `next/font/local` so font generation needs no
Google Fonts request. The console retains Inter variable weights 100–900,
Instrument Serif regular and italic at 400, and JetBrains Mono variable
weights 100–800. CSS variable names and `display: swap` stay the same.

Each font has an adjacent source record and the original SIL Open Font
License. Inter and regular Instrument Serif reuse the website's reviewed
assets. Italic Instrument Serif and variable JetBrains Mono come from the
pinned Google Fonts commit recorded in their source JSON, without changes.
Do not replace these assets without reviewing their source, license and
SHA-256 and performing a real production build with network unavailable.

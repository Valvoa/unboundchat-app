# 04 · Screens (all 101 surfaces)

This doc uses a few conventions:
- **Mobile / Split** notes say how a surface differs by layout class (foundations §5). "Sheet" means a bottom sheet on Android/iOS and a centered dialog on desktop.
- Every page uses the page scaffold unless noted. **Atmo** means an atmospheric background with a pixel field.
- Copy in quotes is final unless it is obviously sample data.
- Prototype source: jump to any surface via the **Screens** drawer. Code lives in the file named next to each group.

---

## Core (`screens1.jsx`, `chat.jsx`)

### 1. Onboarding: 4 pages
- **Frame:** atmo, full screen.
- **Top bar:** 36px intro logo (hidden when two-column), kicker "0N / 04", and **Skip** (ghost, pages 1–3; jumps to page 4).
- **Stage layout:** one column; two columns at container width ≥ 760px (art is a 300px alive intro logo on the start side, with a mono caption at the bottom-start).

| Page | Kicker caption (art) | Hero (accent phrase italic) | Body | Extra |
|---|---|---|---|---|
| 1 Language | CHOOSE YOUR WORDS | "Hello. *Hola. Bonjour.*" | "Choose a language to continue. You can change it later in Settings." | Language radio cards: native name bold over the English name, radio at the end. Selecting one **switches the UI language live**, with RTL for Arabic, Hebrew and Persian. The scroll list is capped at 300px |
| 2 Welcome | OPEN BY DESIGN | "Your AI.\n*Your boundaries.*" | "A private workspace for thinking, creating and getting things done, with the models you choose." | 3 benefits (30px icon tile + 14px text): lock "Your conversations stay yours", plug "Bring your own providers", sliders "Change anything, anytime". Then "No account required to start." |
| 3 Connect | ANY MODEL, ONE KEY | "*One key,* every model." | "OpenRouter is the easiest way to start. One API key unlocks 200+ models from every major lab. You only pay for what you use." | Key-flow diagram: 4 lines of "your device" → animated dashed accent line (moves 16px per second) → provider tile + name/description (OpenRouter "450+ models, one key", OpenAI "direct, with your key", Google Gemini, "Your own server" "Ollama, LM Studio…") |
| 4 Features | THINK WITHOUT WALLS | "Built for *deep thinking.*" | "Folders, system prompts, web search, image generation and zero data retention. End-to-end encrypted sync across all your devices." | 2×2 feature tiles: Folders and system prompts · Web search across providers · Image generation and gallery · Zero data retention |

- **Footer** (column on phones; row at ≥760 with dots at the start and buttons at the end):
  - Square page dots (E16), which can be tapped.
  - Buttons: pages 1–2 **Continue →**. Page 3 **Connect OpenRouter** (key icon; pushes API key setup in onboarding mode) plus secondary **I'll add a key later**. Page 4 **Start chatting →** (E18).
  - **Back** (ghost) from page 2 on.
  - Page 4 also shows the terms line "By continuing you agree to our Terms and Privacy Policy." with links.
- **Motion:** E17 on every page change.

### 2. Conversations list (mobile)
- **Order:** header · New chat · Search · scroll (filters → "RECENT" → rows) · user footer.
- **Rows:** swipe right to favorite, swipe left to delete (with Undo), long-press for the context menu.
- **First-view stagger** (E1). Pull-at-top easter egg.
- **Row menu:** Rename · Add to favorites / Remove from favorites · Move to folder · Add to project · Export · divider · **Delete** (danger).
- **Folders:** tapping a folder filter on mobile opens **Folder contents**. **Projects** opens Projects.

### 3. Sidebar (desktop and tablet)
- Full and collapsed variants (components §6). Selected conversation = `surface` + rail + spark.
- Keyboard: **⌘/Ctrl K** opens the search palette, **⌘/Ctrl N** starts a new chat, **Esc** closes the top overlay or pops.
- Right-click a row for the context menu.

### 4. Search (mobile page)
- **Header:** back + search field (autofocus; "Search chats", or "Search in this chat" when opened from a chat header).
- **Empty query:**
  - "RECENT SEARCHES" pills (history icon); tapping one fills the query.
  - Note: "Full-text search runs on your device, across every chat, title and message."
- **Results:** title matches plus the first message match per conversation, with the match highlighted in both the title and a ~140-character snippet. Tapping a result pops search and opens the chat.
- **No results:** "No results for “q”" with a search-x icon.
- Typing "unbound" fires an easter egg.

### 5. Search palette (split, ⌘K)
- Wide dialog, 10% top margin, max 70% height.
- Field 44 tall with an "esc" badge.
- ↑/↓ moves the highlight, ↵ opens, Esc closes.
- Footer hints "↑↓ move · ↵ open" and "N results".

### 6. Model picker (mobile page) and 7. Model picker dialog (split, 640 × min(680, h−48))
- **Search:** "Search models".
- **Filter strip:** 52px tall, horizontal scroll, no scrollbar. Pills: All, Favorites, Vision, Reasoning, Free, Zero retention (with a PRO tag), Tools, Image, OpenRouter, OpenAI, Google, Self-hosted.
- **Legend:** cost tiers as 8px squares with labels free / budget / low / mid / high / premium / pending.
- **List:**
  - On "All" with no query: "FAVORITES" section, then "ALL MODELS · N".
  - Otherwise a flat filtered list.
- **Row (components §3):**
  - **Tap:** selects, closes, then D11.
  - **Sliders icon:** opens the Model settings sheet.
  - **Star:** toggles favorite (E13 + burst).
- **Empty:** "No results for “q”".
- **Desktop:** the dialog has a header "Models" and a close button, with the list scrolling under a divider.

---

## Chat states (`chat.jsx`, `data.jsx`)

Each state below is one seeded conversation in the prototype, reachable from the Screens drawer.

1. **Empty chat · greeting.** Components §5, empty chat. Suggestions fill the composer.
2. **No model selected.** Components §5, no model.
3. **Reasoning.** Day separator "TODAY" · user "Is 1,000,003 a prime number?" · reasoning block "Thought for 6 seconds" (3 steps) · answer with bold "**Yes.**" plus a second paragraph.
4. **Attachments.** User bubble with file chips "q3-report.pdf · PDF" and "whiteboard.jpg · vision" above it · a 5-bullet answer with bold figures and a follow-up paragraph.
5. **Code + revisions.** Inline code, a Dart code block (header "DART", wrap and copy), and a revision switcher "‹ 2/2 ›" in the meta row.
6. **Web search + citations.** User meta carries a "web search" tag. The answer has inline citations [1][2] and a sources row (2 chips).
7. **Image generation.** Model FLUX 1.1 Pro. The image block (D10 on arrival) opens the full-screen viewer, followed by a follow-up question.
8. **Agent run + approval.**
   - The user message has an "agent" tag.
   - Agent run card: plan, web.search, browser.read and table.compare are done; gmail.send is waiting.
   - Approval card: to / subject / body.
   - Delegated native runs show their own pending approval under the parent
     activity and in its detail sheet, labelled with the subtask title. Each
     control acts on that child and exact saved request; parent permission
     grants remain separate. A stopped parent cannot accept a late child
     approval. Child-only requests also show the needs-you state and reveal
     the approval with reduced-motion-aware scrolling.
   - **Approve** turns the step into "sent to …", closes the corner, bursts success, and toasts "Email sent".
   - **Deny** shows "denied by you" and toasts "The agent will not send it".
   - With Agent Mode on, the composer spacer shows the autonomy chip.
9. **Hermes chat.**
   - Hermes header (components §5).
   - Messages: user "Book the cheapest train to Zagreb on Friday", a tool activity line "browser · comparing 6 departures", the assistant asking "Two fares tie at €18.50. Which one should I take?" with choice pills "07:12, direct" / "09:40, one change", user "/steer take the direct one", and the assistant confirming.
   - The composer has no web, research or agent tools, and shows slash-command hints.
10. **Error + cancelled message.**
    - User bubble with a docx chip, then a **cancelled** user bubble (surface fill + "cancelled" tag).
    - Persistent error banner: "Mistral Large 3 returned 429: rate limited by the provider. Your message was not charged." with **Retry**. Retry removes the banner and streams a reply.
11. **Live send + streaming.**
    - The full D1 sequence.
    - **Stop** works at any phase (D7).
    - **Regenerate** re-streams in place and sets the revision to 2/2.
    - A new chat's title is set from the first message once the reply finishes (auto titles).
    - The conversation moves to the top of the list.
    - **Actions under every finished assistant message:** Regenerate · Read aloud (D13) · Copy (D12) · Share (sheet) · Report (dialog) · Info (sheet).
    - **Actions on the last user message:** Edit (puts the text back in the composer) · Copy.

**Chat header "more" menu:** Rename · Add to favorites · Move to folder · Add to project · Agent settings · Agent runs · Image gallery · Export · Technical info · divider · **Delete chat**.

---

## Chat sheets and dialogs (`screens1.jsx`, `misc3.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Add to chat** (sheet) | Grid of tiles (min 92px): Camera · Photos · Files · CSV / JSON · Project files (opens project files) · Generate image (prefills "Generate an image of "). Tiles stagger 30ms. Note: "Word files are read as text on your device. Images go to vision models." A picked file lands in the attachment tray (D15) |
| 2 | **Rename chat** (dialog, pencil icon) | Field "Title" with autofocus. Cancel / **Save** → toast "Renamed" |
| 3 | **Conversation menu** | See list and header menus above |
| 4 | **Move to folder** (sheet) | Sub = chat title. Rows: No folder, each folder (current one marked with an `accentInk` check), "New folder…" (opens the folder editor). Toast "Moved to X" |
| 5 | **Project picker** (sheet) | Same pattern: No project + projects. Toast "Added to X" |
| 6 | **Export** (sheet) | Option cards JSON ("Full fidelity, re-importable") · Markdown ("Readable, keeps code and lists") · Plain text ("Just the words") · PDF ("For sharing and printing"). Toggles: Include attachments (on), Include reasoning (off). **Export** → toast "Exported as X" |
| 7 | **Technical info** (sheet, wide) | Key/value rows (key in 12 `textTertiary`, value in mono 12 at the end): Conversation ID, Model, Provider, Endpoint, Messages, Prompt tokens, Completion tokens, Cost, ZDR, Created, Synced. Button **Copy as JSON** |
| 8 | **Message info** (sheet) | Model, Time, Tokens (in / out), Latency (first token · tok/s), Cost, Finish reason |
| 9 | **Share** (sheet) | Sub "Shared as text. Nothing is uploaded to UnboundChat." Tiles: Copy text · Copy as Markdown · More… (system share). Each bursts; copy shows the existing clipboard toast. No image option. |
| 10 | **Report** (dialog, flag) | Sub "Reports go to UnboundChat with the reply text only. Your key and other messages are not included." Pills: Harmful / Inaccurate / Off-topic / Broken formatting / Other. **Send report** is disabled until one is chosen |
| 11 | **Compare revisions** (sheet, wide) | Two columns, "VERSION 1" and "VERSION 2". Deletions are struck through in the danger container color, insertions in the success container color. Note "Red was removed, green was added." Buttons: Keep version 1 (ghost), **Keep version 2** |
| 12 | **Full-screen image** | Components §7 |
| 13 | **Image gallery** (page) | Note "N images generated across your chats". Grid of square tiles (min 140px, gap 6), striped placeholders with mono captions, hover ring. Tap opens the viewer |
| 14 | **Web search settings** (sheet) | Sub "Search runs through OpenRouter. Results count toward that request's cost." Engine segmented control (Provider native / Exa) · Max results slider 1–10 · Search context segmented (Low / Medium / High) · Show citations toggle |
| 15 | **Missing attachment recovery** (dialog) | "Attachment not found". Sub "q3-report.pdf was moved or deleted on this device. The message still has its text." File chip with a "missing" bad tag. Buttons: Keep without file / **Locate file…** |
| 16 | **API key required** (sheet) | "Connect a provider to start". Sub about keys going straight to the provider. Card rows OpenRouter / OpenAI / Google Gemini / Self-hosted, each pushing its setup |

---

## Agent (`agent3.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Agent autonomy** (sheet) | Sub "How much the agent may do before it checks with you. Change one character in an approval and it asks again." Autonomy meter F14. Option cards: **Ask every time** (hand; "Every tool that reads or sends something asks first.") · **Semi-autonomous** (shield-check, "recommended"; "Reads, searches and drafts on its own. Asks before anything leaves your device, like sending an email.") · **Fully autonomous** (zap; "Runs every permitted tool without asking. You can still stop it at any time."). A row "Per-tool permissions" opens agent settings. **Apply** updates the composer chip label (Ask every time / Ask before sending / Fully autonomous) |
| 2 | **Agent chat settings** (sheet, wide) | Sub "For this chat. Defaults live in Settings › Agentic chats." Sections: **Run budget** (segmented Use default / Quick / Standard / Deep + Max steps slider 4–80) · **Persona** (row → prompt editor) · **Memory** ("Let the agent save memories", "Reviewed on the Memories screen") · **Skills** (toggles Memory, Task manager, Deep research recipe) · **Permissions** (one row per tool in mono: web.search, browser.read, gmail.send, drive.write, calendar.create, files.write, each with an Allow / Ask / Off segmented control that wraps under the name on narrow screens) · **Browser** (Sandboxed browser; sub differs on Linux: "Bundled Chromium, isolated profile", elsewhere "Page reading only on this platform"). **Done** |
| 3 | **Agent run detail** (sheet, wide) | Title = task. Vitals tags: steps · duration · tokens · cost · "self-checked" (ok). Timeline with per-step timing in mono at the end. "PRODUCED" card: Sources (6), Artifacts (2), Workspace files (3), Memories from this run (1). Actions: Steer (compass) · Extend (+) · **Stop run** (danger) |
| 4 | **Agent run history** (sheet, wide) | Segmented History / Scheduled. **History** rows: status icon (paused `warning`, done `success`, failed `danger`), title, meta "date · steps · tokens · cost", and an **Open** pill for waiting runs. **Scheduled**: a row with a toggle ("Every Monday at 07:00 · Gemini 3.8 Flash") and "Run now" |
| 5 | **Run resources** (sheet) | "Sources": numbered source rows (title, host) with an external-link button |
| 6 | **Workspace files** (sheet) | Header "+" action. File rows with Preview and Remove, meta "size · local copy" |
| 7 | **Artifact browser** (sheet, wide) | Sub "Files and drafts the agent made. Drafts stay on this device until you approve them." Rows: flat-shortlist.xlsx, email-to-ana.draft ("local draft" tag), viewing.ics. Export button on each |
| 8 | **Artifact preview** (sheet, wide) | **Table**: table preview with mono number columns. **Email draft**: To / Subject / Body fields, plus a warning banner "Editing the draft resets its approval." **Calendar draft**: Title, Start/End (2 columns, mono), Location. Buttons: Compare versions (ghost) · **Save draft** / **Export** |
| 9 | **Recipe picker** (sheet, wide, "Use a skill") | Search field. Option cards with badges built-in / learned, capability tags (tags matching send/write use the pro style), and "will ask permission" when a capability sends. Buttons: Clear selection · **Use skill** |
| 10 | **Recipe editor** (dialog, wide) | Name · Description · Instructions (mono textarea) · Tags · **Capabilities** as toggle pills (mono 11.5) |

---

## Hermes (`misc3.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Hermes management** (page, atmo) | Header "+" (pair). Note: "Run a Hermes agent from Nous Research on your own machine, then talk to it from here through our relay." **Gateway card** (open corner): 40px H tile, "Hermes · home server", pulse F13 + "online · hermes.home.lan", tags (model, "3 sessions", "relay e2e" ok), buttons **Open chat** · Rename · Remove. Sections: **Identity** (Nous account, value "alex"), **On this phone** (Android only: Notifications toggle, Voice notes toggle, Hermes files row), **Commands** (Slash commands → help sheet) |
| 2 | **Hermes dialogs** | **Pair**: sub "On your server, run the command below and enter this code when it asks." Code block `hermes relay pair --app unboundchat`, then a big code "7Q4-X2M" (F15) and a wait indicator "Waiting for the gateway…". Buttons: Cancel / **I entered it**. **Rename**: a single field. **Remove** (danger): "Chats stay on this device. You can pair the gateway again later." |
| 3 | **Hermes commands** (sheet) | Sub "Type these in the composer. Tap one to insert it." Rows: /stop Stop the active run · /steer Nudge it mid-task · /queue Line up the next message · /background Run it and keep chatting · /model Switch model for this session · /reasoning Set how hard it thinks · /undo Step back and ask again · /sessions Pick up an earlier session. Each command is mono 13 `accentInk` in a 104px column |

---

## Settings (`screens1.jsx`)

### Settings hub (mobile, atmo)
- **Header:** "Settings" with a search action (opens Search settings).
- **Profile card** (open corner): 48px avatar, "Alex Horvat", email, sync dot + "Synced 2 min ago · 3 devices", tier pill. Tap → Sign-in method.
- **Sections, in order:**
  - **Account:** Subscription or Upgrade to Pro, Devices, Anonymous account.
  - **AI & API keys:** OpenRouter (value "Connected"), OpenAI ("Not set"), Google Gemini, ChatGPT subscription, Self-hosted models (2), Hermes (1 gateway), Helper models.
  - **Chat:** Assistant hub, Agentic chats, Folders, Projects, Model defaults (value = default model), Web search (sheet), SSH targets.
  - **Appearance:** Theme (value), Accent color (value + a 14px accent square), Language (native name), Sound effects toggle, Minimize to tray toggle (desktop only).
  - **Notifications:** Agent run notifications toggle, Show details in notifications toggle.
  - **Support:** iOS only, Tip jar.
  - **About:** Contact developer, Help improve the app (toggle), Check for updates, Version "1.5.140 (525)" (no chevron; the easter egg lives here).
  - **Advanced settings:** one row, "Connectors, model routing, data, security and the danger zone".
- **Footer:** 28px interactive logo + "Made with care in Split · UnboundChat 1.5.140".
- Groups stagger in (E1).

### Advanced settings (mobile)
Sections: Connectors · Model routing (Helper models) · Data · Security & privacy · Danger zone. The danger header is in `danger`.

- **Data:** Sync (On), Backup & restore, Memories, Usage statistics, Budget ("$3.42 of $10.00 this month"), Auto-delete empty chats toggle, Log settings, and Design token gallery (dev mode only).
- **Security:** App lock (value On/Off), Zero data retention toggle with a PRO badge.
- **Danger:** Delete all conversations, Delete account.

### Desktop settings shell (split)
Components §6. The category pages use the same rows. On desktop, **AI & API keys** also contains the "Model routing" group. Sub-pages push inside the pane.

### Theme (sheet)
Three preview cards: **System** (diagonal light/dark split) · **Light** · **Dark**. Each is a 3:4 mini mock with two text bars and an accent bubble, and the selected one gets a 2px `accent` inset. Choosing one plays E14.

### Accent color (sheet)
- Sub: "This accent runs through the whole app, in light and dark."
- A 4×2 grid of 48px circles with names.
- Selected: 3px `surface` gap + 5px accent ring. Hover scale 1.08.
- Choosing one plays E14.

### Language (sheet)
Radio cards; RTL languages show "· right to left". Choosing one applies immediately and closes the sheet.

### Search settings (sheet, wide)
- Field placeholder: "Theme, backup, key…".
- Results are real settings rows. Each subtitle is prefixed with its category in caps (e.g. "DATA · …").
- Tapping a result closes the sheet and performs that row's action.

---

## Account (`settings2a.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Sign-in method** (page, atmo) | Hero "Your history, *everywhere.*" and note "Content is encrypted on this device before upload. We never hold the key to read it." Card: Continue with Apple (Apple platforms only) · Continue with Google ("Quick and easy sign-in") · Use email ("Sign in or create an account with email") · Anonymous account ("No email required. A 12-word phrase is your only key.") → a sheet with **Create new account** ("Generate a 12-word recovery phrase") / **Recover existing account** ("Enter your 12-word phrase") |
| 2 | **Email sign-in** | Segmented Sign in / Create account. Email field · password key field · (create: strength F2 + confirm field with ok/bad state). CTA shows a wait indicator while busy. "Forgot password?" ghost → toast. Create → a **Confirm your email** state: mail icon circle, "Check your inbox", "We sent a link to …", "Back to sign in". An owned password-reset callback projects the same Email family inside the existing app-lock, identity and backup shell: new password / confirmation, Save with joined busy state, and exact Close. The existing route stack remains mounted behind recovery without input or accessibility exposure; system Back, including an existing page or dialog, uses the same exact Close operation. Unavailable proof keeps a localized explanation and Close; it never enables another password update. Secret fields clear on owner, identity or lock replacement and are never saved. |
| 3 | **Anonymous account** | Warning state card "This phrase is the only way back in" / "There is no email and no reset. Write it down and keep it offline." Recovery phrase card (F3) with **Reveal phrase** → Copy (toast "Copied. Clipboard clears in 60 seconds.") / Hide. Checkbox "I saved my recovery phrase" / "I understand that losing it means losing access to synced data." **Continue** is enabled only after reveal + check, and opens Recovery confirm |
| 4 | **Recovery phrase entry** | Note "Enter your 12 words in order. Paste the whole phrase into the first field to fill them all." Grid of 12 word inputs; correct ones turn success. A progress meter shows filled/12. **Recover account** (0.5 opacity until valid; invalid → warning toast) |
| 5 | **Recovery phrase confirm** (dialog) | "Confirm your phrase". For word #3, #7 and #11, pick the right one of three mono pills. Wrong → shake F4. Correct → Anonymous email dialog |
| 6 | **Anonymous email** (dialog) | "Your anonymous account". Sub "This address identifies your account. It cannot receive mail." A big mono box with the address. **Done** → home + toast "Account created. Sync is on." |
| 7 | **Subscription** (page, atmo) | Kicker "Your plan" / "All access". Headline "Unbound *Pro*" (40). Line "Renews 12 October 2026 · billed through Google Play" or "Pay for models, not for access to them." Two **plan cards** (Monthly €4.99 "per month"; Yearly €39.99 "€3.33 per month" with a "SAVE 33%" ok tag floating on its top edge). Selected card: 2px `accent` inset + glow, hover lift. Feature card with checks (6 items: E2E sync; Agent mode with approvals; Web search with citations; Scheduled and cloud backups; App lock; Custom personas, zero-retention filter). CTA "Manage in Google Play" (Pro) / "Start 30-day free trial" (free; on success: rain in `warning` + toast "Welcome to Pro!"). Ghost buttons: Restore purchases · Devices. Note: "On iPhone, iPad and Mac these features are included at no charge." |
| 8 | **Upgrade prompt** (sheet) | Kicker "Pro feature", headline "{Feature} is part of *Pro*", explanatory body, 3 checks, CTA "Try 30 days free", "Not now" |
| 9 | **Subscription key required** (sheet) | "Add a key to use Pro features". Sub explains that Pro unlocks the feature and the key pays the provider. CTA "Add OpenRouter key" |
| 10 | **Devices** (page) | State card "3 of unlimited devices" / "Pro works on as many devices as you like." (Pro has no device limit since 2026-09-30.) Rows: device icon, name, "this device" acc tag, "OS · active {time}", and a sign-out icon button on the others (toast "{name} signed out") |
| 11 | **Tip jar** (sheet, iOS) | Sub "Everything is included on Apple devices. If UnboundChat helps you, a tip keeps it independent." Three tip cards (€1.99 Coffee, €4.99 Lunch, €9.99 Dinner; serif 32 amount). Tapping one → burst → thank-you state (80px intro+alive logo, "Thank you, Alex.", "Your tip goes straight into the next release.") |

---

## AI & keys (`settings2a.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **API key setup** ({Provider} API key) | State card: configured → ok "API key configured" / "Enter a new key to replace it.", otherwise acc "Connect {Provider}" + a description. "API KEY" key field (placeholder `sk-or-v1-…`, `sk-proj-…` or `AIza…`). Note "Get a key at {url}. It is stored in secure system storage and only sent to {Provider}." CTA **Save and validate** (F1). OpenRouter adds a row "Sign in with OpenRouter instead" / "Creates a key for you, no copy and paste". Configured adds a danger ghost **Delete API key** → confirm dialog. In onboarding mode a successful save pops back |
| 2 | **ChatGPT subscription** | State card "Use your ChatGPT plan" / "Sign in once and use the models in your ChatGPT subscription." CTA **Connect ChatGPT** → device-code state: "Open chatgpt.com/device and enter this code:", big code "WDJB-MJHT" (F15), Copy, "Waiting for approval…". Connected state: ok card "Connected" / "email · Plus", then **Disconnect** |
| 3 | **Self-hosted endpoints** | Header "+". Note "Any OpenAI-compatible server: Ollama, LM Studio, llama.cpp, vLLM or LocalAI. Nothing leaves your network." Rows: server icon, name, URL, value "{n} models" with a sync dot. **Add endpoint** (new-chat style button) |
| 4 | **Edit / Add endpoint** | Name · Base URL (mono; scan animation while testing) · API key (optional; "Leave empty if the server has none"). Test connection (ghost) → toast "Connected. 3 models found." and a "MODELS FOUND · N" card of toggle rows · **Save**. Edit mode adds **Remove endpoint** → danger confirm |
| 5 | **Helper models** | Note "Small background jobs use these models. Turn them off to keep a chat fully local." Sections, each with an optional toggle row and a "Model" row with the current value: Auto-generate chat titles (toggle) · Audio transcription (toggle) · Audio playback (toggle; option "Device speech engine") · Agent maintenance model · Agent worker model. A disabled toggle makes its Model row 0.5 opacity |
| 6 | **Helper model picker** (sheet) | "Select helper model", sub = the helper name. Cheap models (free/budget/low) as model rows without tags. Tap picks and closes |
| 7 | **Model settings** (sheet, wide) | Title = model name. Sub "Provider · ctx context". **Sampling**: Temperature 0–2 (0.1 steps), Max tokens 256–32768. **Reasoning effort** (reasoning models only): Low / Medium / High. **Privacy**: "Zero-retention endpoints only" + PRO. **System prompt override** textarea ("Leave empty to use the chat's persona"). Buttons: Reset / **Save** |

---

## Chat settings & connectors (`agent3.jsx`, `misc3.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Assistant hub** (page, atmo) | Segmented under the header: Personas / Skills / Memories. The content sits in a rounded panel (`surface`, radius 20). **Personas**: "14 built in · tap to set the default", a "Custom + PRO" pill, and a grid of persona cards (min 150px; icon tile, name, 2-line description; selected = `accentContainer` + 1.5px `accent`; double-click edits). The 14 personas: Assistant, Coder, Writer, Translator, Roleplay, Tutor, Analyst, Brainstorm, Summarizer, Tracker, Concise, Researcher, Coach, Professional. **Skills**: option cards (built-in / learned) → recipe editor, plus a **New skill** button. **Memories**: search field and memory rows (F12). Empty state: "Nothing remembered yet." |
| 2 | **System prompt editor** (dialog, wide) | "Edit {name}" / "New persona". Name · System prompt textarea · Default model (pill-style button with a provider tile) |
| 3 | **Agentic chats** (page) | Note on per-chat overrides. **Defaults**: Autonomy (value) · "Tools, budget, memory and browser" · "Start new chats in Agent Mode" toggle. **Library**: Skills ("4 skills, 1 learned") · Run history and schedules. Footnote: "Agent Mode needs a tool-capable model through OpenRouter. It will not run shell commands, install packages or execute code it downloaded." |
| 4 | **Folders** (page) | Header "+". Card of folder rows (sub "{n} chats", trailing edit button). **New folder** button |
| 5 | **Folder contents** (page) | Header: 44px hue tile, name, "{n} chats · long-press to select". Rows are conversation rows. Long-press or right-click toggles **selection mode**: the header shows "{n} selected" with Move / Remove from folder / Cancel, and selected rows are tinted `accentContainer`. Empty: "This folder is empty." Header actions outside selection: Edit folder, New chat |
| 6 | **Folder editor** (dialog) | A 48px live preview tile + name field. **Color**: 8 swatches (32px, radius 9, hue-tinted; selected = 2px inset + check). **Icon**: 8 choices. Buttons: Delete (edit only; toast "Folder deleted. Chats kept.") · Cancel · **Save** |
| 7 | **Projects** (page) | Note "A project groups chats with shared files and instructions. The agent can read and write its files." Rows (sub "{n} chats · {n} files") → Project files. Edit button. **New project** |
| 8 | **Project editor** (dialog, wide) | Name · "Instructions for every chat in this project" · Default model |
| 9 | **Project files** (sheet, wide) | Sub "{n} files · the agent can read and write these". Header "+". File rows (meta "size · edited {when}") with an attach button (adds to the composer tray). Tapping a row opens the preview |
| 10 | **SSH targets** (page) | Note on approvals. Rows: terminal icon, name, "user@host:port · ed25519" → editor sheet (Name, Host + Port, User, Private key; Test → toast with fingerprint; **Save**) |
| 11 | **MCP servers** (page) | Rows: plug icon, name + tag ("{n} tools" ok / "off"), mono URL or command, toggle. **Add server** sheet: segmented Remote (SSE) / Local command, Name, URL, Auth header |
| 12 | **Google connector** (page) | **Status** state card (ok: account + "Drive, Gmail and Calendar granted", with a refresh button that bursts; or warn "Not connected"). **Agent access**: Drive / Gmail / Calendar, each with a segmented Off / Read / Draft (Drive: Write). Choosing Draft/Write opens a confirm "Allow {X} write actions?" / "The agent will still ask before anything is sent or shared." **Actions**: Reconnect · Disconnect (danger → confirm) or Connect Google. **Privacy** note |

---

## Data & security (`settings2a.jsx`, `settings2b.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Sync settings** (page) | Sync hero F10 (title "End-to-end encrypted sync" / "Sync is off", meta "AES-256-GCM · last synced 2 min ago · 3 devices", toggle, **Sync now**). **What syncs**: Chats, folders and projects (always on; tapping explains why) · Attachments · Sync on mobile data. **Encryption**: Sync passphrase ("Needed on every new device. Keys are derived with Argon2id.") · Recovery phrase. **Status**: Sync conflicts (pro tag "2") · Devices · "Choose what to keep on first sync". Footnote on readable metadata. Off: CTA **Sign in to sync** |
| 2 | **Sync passphrase** (dialog) | Sub "Your passphrase never leaves this device. Without it, synced data cannot be read. Not even by us." Passphrase + strength + repeat (ok/bad) |
| 3 | **Initial sync choice** (dialog) | "This device already has chats". Radio cards: **Merge both** · **Use cloud data** (the primary button becomes danger) · **Use this device** |
| 4 | **Sync conflicts** (page) | Header action "Resolve all" (menu: Keep all local / Keep all remote / Keep all both). Per conflict: section header = item name, then a card with a two-column compare (THIS DEVICE / REMOTE, device icon, content, "when · device") and pills Keep local / Keep remote / Keep both (F11). Empty: alive logo, "All in sync", "No conflicts left to resolve." |
| 5 | **Security key** (dialog, shield) | "Enter security key" (or a custom title). Key field; fewer than 4 characters → shake. **Unlock** |
| 6 | **Backup & restore** (page) | State card "Last backup: today, 03:00" / "Encrypted · 42 MB · local and R2". Row of 2 CTAs: **Back up now** · **Restore** (secondary). **Security**: Encrypt backups ("Scheduled backups are always encrypted") · Change encryption password. **Destinations** (toggles): On this device · Google Drive · S3 storage · Network share. Turning one on opens the destination sheet. **Automatic backups**: toggle · Frequency segmented (Daily / Weekly / Monthly) · Preferred time (03:00) · Wi-Fi only · Keep last (1–30 slider, "N backups") |
| 7 | **Backup destination** (sheet, wide) | Sub "Credentials are stored in the system keychain." **S3**: provider segmented (Cloudflare R2 / Backblaze B2 / AWS / Other), Account ID, Bucket, Access key ID, Secret. **Network share**: Address, Username, Password. **Drive**: Continue with Google. Buttons: Test connection · **Save destination** |
| 8 | **Backup progress** (dialog) | "Creating backup" / "Restoring backup". F6 progress bar + step label (Collecting chats → Packing attachments → Encrypting → Uploading to R2 → Verifying) + mono percent. "Run in background". Auto-closes with toast "Backup complete · 42 MB" |
| 9 | **Restore** (page) | Warning card "Restoring replaces your current chats". Sections Local backups / S3 storage (rows with a **Restore** pill) and Import ("Restore from file", "Import a .ubbackup file"). The flow is Security key → progress |
| 10 | **Usage statistics** (page) | Header action: reset (rotate-ccw) → danger confirm. **API balance** state card "$18.64 left on OpenRouter" + a Budget pill. Segmented Today / This week / This month. **Overview**: 4 stat tiles with F7 (Conversations, Messages, Bookmarked, Total tokens). **Activity · 7 days**: pixel chart F8 with mono day labels (today in `accentInk`). **Tokens by provider**: F9 bar + legend with percentages. **Models used**: cost-tile rows with message counts and mono cost ("pending" for unknown). Note "When a price isn't known yet it shows as pending. It never shows as free." |
| 11 | **Budget** (sheet) | Serif "$3.42" of "$10.00 this month" with a meter (switches to `warning` above 80%). Card: Budget alerts toggle · Monthly slider ($1–100) · Daily slider ($0.25–10) · "Stop requests at the limit" toggle. **Save** |
| 12 | **Log settings** (page) | **Enable logging** toggle. **Categories**: Essential · Troubleshooting · Analytics · Debug ("Verbose. Slows the app down."). **Retention**: "Keep logs for" 1–30 days. **Actions**: View logs (expands an inline preview of mono lines with a colored level column INFO / WARN / ERROR) · Export logs (menu: Full diagnostic / Metadata only) · Run cleanup now · Clear logs (danger → confirm). **Performance**: monitoring toggle → "Severe jank" slider 16–200ms |
| 13 | **Design token gallery** (dev mode) | Header tag "dev mode". **Colors**: swatch grid (min 150px) of all color tokens; tapping copies `var(--ub-x)` with a burst. **Type**: role name in mono next to a sample. **Radius**: 64px squares. **Motion**: F18 rows |
| 14 | **App lock** (page) | State card with the toggle at the end (on: "App lock is on" / "UnboundChat asks for your PIN or fingerprint when it opens."; off: warning copy). When on: **Lock method** segmented PIN / PIN + biometrics · **Options**: "Lock when the app goes to background" ("Also hides content in the app switcher") + Lock delay segmented (Immediately / 1 min / 5 min / 15 min) · **PIN**: Change PIN (lock screen in set mode) · Preview lock screen. Note "On Linux the app lock uses the PIN only." |
| 15 | **Lock screen** (full screen, atmo) | 88px intro + alive logo, serif 30 "UnboundChat is locked" (set mode: "Choose a new PIN"), status line ("Enter your PIN" / "Wrong PIN. Try again." / after 3 fails "Hint: …" / "Six digits"). PIN row F5. Keypad: 3×72px round keys, gap 14, digits 26/300, letter subtitles 9px +1.5. Bottom row: fingerprint (flat), 0, delete (flat, mirrored in RTL). A physical keyboard also works (digits and Backspace) |

---

## About & danger (`settings2b.jsx`)

| # | Surface | Content & behavior |
|---|---|---|
| 1 | **Contact developer** (sheet, wide) | Segmented Bug / Idea / Question. **Your email** (prefilled with the account email; required and validated; invalid → red border + "Enter an email so we can reply.") · **Message** (placeholder "What happened, and what did you expect?" for Bug, otherwise "Tell us more") · checkbox "Attach sanitized logs" / "No message content, keys or file names". **Send** → state "Sent. Thank you." / "Replies usually arrive within two days at {email}." |
| 2 | **Check for updates** (dialog) | Checking: wait indicator + "Contacting releases.unboundchat.net". Available: "UnboundChat 1.5.141" with a checklist of changes and buttons Later / **Download · 138 MB** → F6 progress → "Ready to install" with Later / **Restart now** |
| 3 | **Delete all conversations** (dialog, danger) | Sub states the count and that deletion propagates through sync. Field "Type DELETE to confirm". **Delete everything** is enabled only when it matches |
| 4 | **Delete account** (dialog, danger) | "Delete your cloud account?" Sub about the server-side cleanup, and that local chats and backups stay under your control. Warning banner: "Your Pro subscription is billed by Google Play. Cancel it there, or it keeps renewing." |

---

## Global states used across screens

| State | Treatment |
|---|---|
| **Stub / empty** | 64px alive logo, serif 30 title, 14px `textTertiary` line |
| **Toasts** | Components §7. Common copy: "Copied to clipboard", "Code copied", "Added to favorites", "Removed from favorites", "Chat deleted" + Undo, "Renamed", "Stopped. Nothing after this point was charged.", "Key saved to the system keychain", "Email sent" |
| **Pro gating** | PRO tags on gated rows or pills. Tapping a gated capability on the free tier opens the Upgrade prompt |


### Home and conversation list: restored 1.5.170

- Home always uses the conversations list on phones and the existing chat with
  sidebar on split layouts, inside the startup, lock and backup hosts.
- There is no Agents Home, switch card, Home setting or fresh-install mode.
  The retired device-only preference is removed on upgrade, with one logged
  completion. Addressed chats keep their routes.
- Restore the 1.5.170 header, filters, footer and full-width row separators.
  Compact rows have an avatar with its unread dot, a one-line bold title and
  right-aligned time/bookmark. When present, the grey preview uses one line
  with ellipsis and the original 2-pixel gap below the title. No engine label,
  second preview line, separate time line or visible menu button.
- Long press and right click open the existing menu, including archive and
  rename. Swipe retains delete and bookmark. The Archived filter appears only
  when at least one saved conversation is archived.
- Pending, unknown, rejected or unavailable states use a small trailing status
  icon with a localized Semantics label, never an extra text line. The title
  labels the same node that owns tap, long press and swipe actions.
- Keep the unified data projection, Hermes rows, tolerant row loading and
  structured logs. Test light/dark, phone/split/desktop, accents, RTL, keyboard,
  large text and reduced motion against the 1.5.170 golden images.

### Phase 1 amendment: unified list and model picker

- One canonical data projection supplies phone, sidebar, archive and search
  labels. Headers read only the same saved gateway label. Order is message activity, then descending local ID. Search includes
  archived saved chats. Projects remain native-only; Favorites retain both.
- Shared rows use the compact 1.5.170 layout above. The saved preview renders
  as one line; engine and origin remain in the data projection. Menus and swipe actions retain their semantics.
- Archive changes this device only. Delete explains that the agent's server
  data stays. Persisted pending/unknown/rejected results remain visible; pending
  or unknown deletion blocks all send paths until the data owner settles it.
- The 1.5.170 model picker opens directly with its existing search, filters,
  recent choices, favorites, prices and provider setup. A Hermes chip uses the
  same filter style and lists saved gateways as model-style rows with names
  and small availability labels. Offline entries stay visible and disabled.
  No intermediate engine sheet or duplicate model entry point remains.
- Agent selection opens an unsaved text composer. First Send atomically saves
  the chat and first queued message. Deadlines retain actual work, so a late
  save cannot create a second chat. Switching engines opens a fresh chat;
  ordinary model changes keep their current chat.
- Keep loading bounded, cached availability explicit, keyboard focus visible,
  and state labels equivalent under RTL, large text and reduced motion.

### Agent threads in the list

This design keeps a scheduled or agent-opened thread
from reading as a second chat with its parent's name.

- Only the all-chats list groups: the phone RECENT list and the full desktop
  sidebar. A family is the parent chat followed by its agent and scheduled
  threads, sorted by its newest member, then the parent's ID. Archive,
  Favorites, folders, projects, search and one agent's chats stay flat. The
  collapsed desktop rail is unchanged.
- A thread groups only under a parent that is in the same list result, not
  archived and on the same gateway account. Branches and legacy linked chats
  stay flat and unmarked. Any other agent thread stays flat with the marker.
- The parent row is unchanged and keeps its own time. A grouped thread row is
  the same row with the same actions, swipe and menu. Its leading box has the
  icon tile's size and holds a 16px `AppIcons.threadReply` glyph in
  textTertiary, mirrored in RTL; the unread dot stays on that box. When the
  trimmed title is empty or repeats the parent's or a sibling's, the title is
  “Thread · Mon, Nov 17” from the creation date. Never a time or a guess.
- A flat agent thread keeps its avatar and title and shows a 14px glyph in the
  badge slot with the “Thread from the agent” tooltip.
- The two newest threads, and any unread, pending, busy or selected thread,
  are always shown. Two or more others fold behind one row, “Show 28 earlier
  threads”, that follows them and keeps its place when opened; the earlier
  threads appear below it. One hidden thread is shown instead. The row uses a
  16px chevron in a leading box of the same width, preview-size text in
  textSecondary and a 44px minimum, with no swipe or menu. Open state lasts
  for the app session. Rows appear at once; no animation is added.
- Semantics: a thread reads its title, then “thread from the agent in
  <parent>”; a parent adds its thread count after the title; the fold row is a
  button with its visible label, expanded state and a “Threads in <parent>”
  hint. The title stays on the node that owns tap, long press and swipe.


### Phase 11 amendment: Agent needs you desktop viewer

DesktopViewerScreen is a phone route and a full pane on tablet. Reuse the
neutral canvas, screen title, supporting copy and wrapping CtaButton actions.
Watch is the initial mode; Take over opens exact confirmation before the T3
biometric/lease exchange. Hand back is a separate explicit action. In control,
a localized Keyboard CTA opens an ephemeral input with suggestions and clipboard
disabled; characters become ordinary RFB key events, never chat or paste data. Background,
lock, link loss and close never release the lease. Locked/paused/unknown states
replace the platform view; a reconnect starts Watch with fresh keys. Clipboard
is always off. Status is a live Semantics region; every action has its visible
label as its semantic name. Reduced motion uses the shared button policy.
Pixels appear only after capture protection is confirmed by the host.

### Pro account gate (1.5.199)

The subscription page keeps its hero, live prices, plan grid and comparison.
When signed out, `AccountGateNote` precedes the CTA and the account-sync footer
is hidden. Buy opens `AccountGateSheet` through `showAppSheet`, using the existing
wide dialog on desktop. Its shield tile, title, supporting body,
three check facts, anonymous-account primary, Sign In secondary, helper and
selected-plan note use the existing authentication sheet tokens. The restore
variant uses the restore tile, optional store-not-found note, Sign In primary,
phrase-recovery secondary and anonymous-account footnote.

Close precedes primary and secondary in keyboard traversal, with initial focus
on primary. The title is a semantic header. The return strip and preparing or
warning/retry changes are live regions. All CTAs retain the 48-pixel shared
minimum; Close has a 44-pixel target. Only existing accessible sheet/dialog and
CTA motion is used. Anonymous creation and recovery open their existing routes
directly. A consumed pending action cannot resume twice; expiry and identity
mismatch drop automatic continuation. Existing Pro skips checkout.

The store-Pro Cloud card is not implemented here: account-linked Cloud
membership and a typed purchase-ownership conflict result are absent in this
tree. There is also no direct-APK billing discriminator; do not infer web billing
from an unavailable store. Neither limitation changes device entitlements.

### Honest Simple and Encrypted agent modes

Settings → Agents starts with Add an agent and a shared SettingsCard: Encrypted
first, then Simple as a button disclosure with expanded semantics. The Simple
panel follows at AppSpacing.s when opened, and stays open for active, expired,
uncertain or issuing enrollment. Close setup collapses it. There is no opening
animation. The existing setup/server/rich-answer/alert rows follow in their own
card, then Refresh and the agent list. Keyboard order follows that same order.

Each agent head is immediately followed by a neutral, non-interactive mode row.
Encrypted says only the user can read its chats; Simple says the relay can
technically read them. Replaced connections retain their replacement note and
Remove action. Simple's encryption action explains installing Unbound Connector.
SettingsRow.subtitleMaxLines is null only for these mode disclosures and choices
and the encryption action; complete title and subtitle form the semantic label.

Simple chat status appends “ · Simple mode” in textTertiary to the same 11px
supporting text. It adds no icon or control. Encrypted and legacy history retain
their lock/history icons. Loading, failed pins and unavailable eligibility show
no Simple suffix. Compact large-text headers expose the disclosure and its
explanation in the title semantics. The one-time notice and Encrypted-only
first-run pairing remain as shipped. Runtime goldens cover 360 and 1280, English
and Russian, both themes, approval and large text with reduced motion.

### History import amendment: paired offer, filters and provenance

This design extends the existing
Import past conversations page. On pairing success, after Start chatting and
any migration removal offer, an authenticated historyImport capability enables
HermesHistoryOffer. A live checking line uses PixelHopIndicator(.6). A nonempty
selectable inventory shows SettingsCard with section title, count explanation,
up to four platform counts, privacy note, secondary Choose conversations CTA,
and a supporting line naming Agents → this agent → Import past conversations.
Empty, failed, timed-out and unsupported offers collapse; discovery never imports.
The shortcut opens the same controller-backed Settings page.

The controller loads at most 25 metadata pages of 20, publishing received rows
while loading, then sorts newest startedAt first with session-ID ties. Explicit
Show more handles larger inventories. After loading, two or more platforms show
a wrapping PillChip row: All · total, then platforms by descending count. Counts
include imported sessions. Selection survives filtering; Select all and Clear
affect visible selectable rows only. The pinned action counts all selected rows.
Chips remain usable during running or paused imports; rows remain locked.

The running StateCard explains that the app stays usable and closing it pauses
the import. Failed rows have a danger warning tooltip before the 44px checkbox,
include Not imported in their semantics, and are preselected after completion.
An all-imported inventory uses the existing success StateCard with the new-session
explanation, no selection action and no pinned CTA. Imported rows use a 44×44
check-only trailing area with an Imported tooltip and semantic status. SettingsRow
keeps its established three-line title and source/date/count subtitle.

Imported read-only Hermes chats show neutral provenance on the avatar bottom-end:
a circle of 18px at end -4 / bottom -4, surfaceRaised fill, 2px canvas border,
11px source-platform icon in textSecondary. Phone, desktop/sidebar and search
share this mark and announce Imported from {platform}; unread stays top-end.
One Hermes list projection reads provenance, without per-row database streams.
No new motion: shared pixel indicators and chips retain reduced-motion meaning.
Keyboard order is back, chips in reading order, Select all, rows, pinned action;
checkboxes share the row's single focus target and Space toggles the row.

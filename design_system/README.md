# UnboundChat design system

Status: **Open Rail — approved direction**

Open Rail is the full-app visual and motion direction. The package in
[`open_rail/`](open_rail/) is the design reference. Its prototype uses Chromium
and network CDN scripts; it is not runtime code. The working notes are not
part of this copy.

## Open Rail implementation map

- [`open_rail/README.md`](open_rail/README.md): concept, fidelity and file map.
- [`open_rail/docs/`](open_rail/docs/): final design values, screen inventory,
  motion recipes and QA list.
- [`open_rail/prototype/`](open_rail/prototype/): interactive reference.
- Rollout and ownership notes are not part of this copy.

The Candidate 07 lab is a superseded reference, frozen and kept for history.
Open `design_system/index.html` directly in a browser to view it. Do not port
it. Its structural check remains at `dart run tool/check_design_preview.dart`.
Implement Open Rail against the current Flutter source; historical app
screenshots were not used as design evidence and are not evidence now.
Prototype renders are comparison aids only.

## Implementation boundary

Open Rail changes presentation only. Information architecture, behavior and
copy intent stay the same. Design surfaces absent from current code are not
built, except the model-picker cost legend in amendment A1. Lane scopes are
in working notes that are
not part of this copy.

The static logo is the transparent, complete vector at `assets/icons/logo.svg`.
Only `lib/shared/widgets/open_rail/animated_ub_logo.dart` may draw the mark
programmatically. Tests pin its geometry to the SVG and its resting pixels to
`UnboundLogo`; there is no PNG fallback. The SVG embeds no raster and retains
the shared `translate(15 -70)` alignment, filter-free outline layers and a
12-unit dark-blue under-stroke for every particle. Its cyan glow uses
concentric translucent vector layers. It has no background plate. Never add
`<filter>` or `<fe*>` nodes, substitute a raster, or recreate removed
treatments. The package `logo.svg` carries C2PA metadata; never vendor it or
copy it over `assets/icons/logo.svg`.

## Implemented runtime patterns

The Templates page includes three static implemented-runtime records derived
from the shipped Flutter UI. **Hermes management** records the single
Chat-settings placement, explicit enrollment sequence,
manual refresh/freshness language, recovery-aware controls, and
local-versus-relay data ownership copy. **Rich
Hermes chat** records the isolated messenger transcript, authenticated Markdown,
durable replies, read-only reactions, generic transient status, and existing
delivery/recovery controls. **Hermes controls and linked chats** records
authenticated prompt choices, submission-versus-execution truth, direct Stop
beside transient status, native Rename, in-place Branch, checkpoint and
session-model controls in the header menu, advanced insertion-only command
help, and exact saved-parent navigation. Native commands keep the existing
outbox and show relay admission separately from execution; the stock reply
stays in the chat. Controls recheck their current account, partition, route, and
cached topology at action time. Missing local parents remain visibly
unavailable, while saved history is still readable offline or after relay
lifecycle changes. Scheduling stays ordinary chat guidance, and linked-chat
compatibility does not promise that an older conversation can seed a linked
history. These records document the Flutter implementation; none is a new
`data-template`, and this does not change the Open Rail surface
inventory.

**OpenClaw in existing agent screens** retains
these surfaces and components. The management title and picker filter are
Agents; rows show the authenticated engine before their existing status, with
H/O in the existing avatar plate. OpenClaw approval uses the warning status
and an in-card note: **Approve this phone on your server.** Then the explanation,
the existing server-setup command block labelled OpenClaw with
`openclaw devices approve <requestId>`, and the automatic-update line. Copy
exposes “Copy approval command”. The note disappears when the profile is ready.
Chat headers keep the conversation title; the avatar letter shows the engine; a
pending approval shows the amber status and opens that agent in Agents. Prompt titles use the agent name, and decisions remain in the offered
order. Model access, import, Branch, Rollback, model switch and slash commands
follow the authenticated capability flags; old connectors retain Hermes
policy. Agent-visible identity and recovery copy use the display name, with
the engine as fallback. This extends existing screens without changing the
server-setup composition or adding a surface.

The **Hermes files and voice** specimen records the bounded A3 media controls:
one file with a caption, recording with a 60-second limit, verified save/share,
and explicit unavailable-file actions. It is a synthetic-test implementation
record, with media off by default. It does not change the Open Rail surface
inventory.

Since September 13, Hermes matches the current ordinary Flutter
chat design. The ordinary chat window is the visual reference: the same canvas,
header, two-row composer and pill controls, user gradient bubbles, unboxed
assistant text, attachment and playback treatment. Only controls that do not
apply to Hermes are omitted. Hermes replies, command help, prompts, delivery,
recovery and file actions keep their existing behavior. Share pure presentation
without importing the ordinary chat's AI or billing runtime. This narrow parity
change supersedes the earlier separate Hermes appearance; Candidate 07 HTML chat
templates remain frozen.

**Hermes message buttons** use an in-band trailing `buttons` block and the
shared neutral outlined button style. Selection comes from replies in the
transcript; silent presses stay hidden. Built-in commands require confirmation.
This records an implemented runtime pattern and does not change the Open Rail
surface inventory.

**Interactive action chips** keep their quiet resting style and gain a visible
accent focus ring for keyboard use. Tab follows the action order; Enter and
Space activate the focused chip, and the focus ring stays visible with reduced
motion. This records the shipped Flutter behavior and does not change the Open
Rail surface inventory.

**Telemetry choice** composes the existing AppDialog and two title-only
OptionCards: Send, then Don't send, equal in height, with no preselection and
no default action. A tapped card shows its busy state while the other is
disabled; a failed save adds a warning callout in the onboarding notice's
temporary tone and returns focus to the tapped card. This records an
implemented runtime pattern and does not change the Open Rail surface
inventory.

**Agent autonomy** reuses the plan-style selectable card for Ask every time,
Semi-autonomous and Fully autonomous, plus Use default in a chat: mode glyph,
title, one-line summary, plain-language "Does on its own" and "Asks you first"
lists, and a radio mark. Accent marks only the selected card; Fully autonomous
carries a small caution line. The composer shows a quiet mode pill beside Send
that works before a chat exists and drops its label rather than truncating it.
This records an implemented runtime pattern and does not change the Open Rail
surface inventory.

**Agent browser live view** extends the agent live run. While a run
has a browser session, a compact tile under the run overview shows the latest
frame, the site, and a Live dot that breathes only while the page loads or the
agent acts. The tile opens a full-height sheet on phones and a large dialog on
desktop and wide tablets: a read-only address, the running page behind a light
veil ("Agent is browsing — Take control to use the page"), the activity line,
Stop, and Take control. In control, the veil lifts, the page gains an accent
focus outline, back/forward/reload and an editable address appear, and a live
banner says the agent continues on Give back; a sign-in or check pause uses the
attention tone and names the reason. Agent Mode defaults gain an Agent browser
section with Stay signed in, the signed-in sites with Forget, and a confirmed
Forget all sites. Reduced motion keeps every label and state. This records an
implemented runtime pattern and does not change the Open Rail surface
inventory.

**Agent runtime v2 chat activity** keeps the chat primary. Under a v2 answer, a
quiet 44-pixel status line names what is happening ("Reading example.com",
"Needs you · …", "Worked for 42s · 5 steps") beside a live dot, an attention
hourglass or a terminal glyph. It expands into one neutral surface holding the
plan checklist, the model's interim text in italics, and one row per tool
family ("Searched: …", "Read 3 pages", "Wrote brief.md") with a status or
duration; each row expands to its input, result and cited sources. Approval,
draft, question and browser-recovery rows, and the live browser tile, are the
existing components below it. Failures, the step limit and interruptions get
one tinted banner with the real reason (and Resume when the turn can resume).
Learning receipts are one-line rows that open a diff with Undo, or Approve and
Discard for a staged memory change. A plain answer shows no activity chrome.
Reduced motion turns every reveal into an instant switch. This records an
implemented runtime pattern and does not change the Open Rail surface
inventory.

**Agent runtime v2 Tasks, Projects and Home** replace Folders with Projects
and give personal to-dos their own place. Tasks opens from a Tasks row under
Favorites in the chat list and the desktop sidebar (its count is what is
overdue or due today). The screen is a settings-style page with Today,
Upcoming and Done as segmented pills, a quick-add field, and headed cards of
task rows: the Open Rail square check box (its border carries high or medium
priority), a title that wraps to three lines, and one meta line for due time,
priority, reminder and, for tasks the agent made, an accent link to the chat.
Section headings name the day, so rows under them show only the time. Editing
is one sheet (a dialog on desktop): title, notes, date and time pills,
priority pills, and a reminder switch that explains why it is off. Projects
lists every project (migrated folders included) as hue-tinted tiles sorted by
name, with a pinned Home row. A project page carries its name, counts and a
New chat call to action, then Chats, Files, Instructions and Skills as a
scrolling pill row. Files and Home share one browser: breadcrumbs, Upload,
and file rows with the folded-page glyph and a menu for preview, rename, move,
version history, save or share, and delete. Files the runtime reads carry a
plain-language hint instead of their metadata. The instructions editor is a
monospace field with a live meter against the 20,000-character context cap
that turns to the warning tone past it. Previews reuse the in-app media
preview; CSV opens as a table with a pinned header and right-aligned mono
numbers. Deleting a project says what happens to its chats and files. Reduced
motion turns every reveal into an instant switch. This records an implemented
runtime pattern and does not change the Open Rail surface inventory.

**One-time news card** tells people who update that the source code is open. It
is the open-corner card of the upgrade reminder, in the same place: first in
the scrolling chat list on phones and first in the sidebar list on wide
screens. It never sits in the chat pane, over a dialog or in the collapsed
sidebar. A code glyph and title, a short text, two text links with an outward
arrow and a 44-pixel Close make up the card. It has no entrance motion, badge,
sound or accent fill. It waits for another start while an app update, a locked
sync or the question about reports needs an answer. After Close nothing takes
its place until the next start, not even the upgrade reminder. Settings → About
keeps a Source code row. Close, a confirmed browser handoff or finishing onboarding
saves a device-local flag. A failed save can let the card appear again.
The welcome page puts a quiet source link immediately below the no-account
line. It opens the repository without advancing onboarding or dismissing the
news. This records an implemented runtime pattern and does not
change the Open Rail surface inventory.

**Home and conversation list: restored 1.5.170.** Home always uses the phone
conversation list or the existing split chat/sidebar. Compact rows keep an
avatar unread dot, one-line title, optional one-line grey preview and trailing
time; actions stay on long press,
right click and swipe. Archive is shown in filters only when it has chats.
Pending/unavailable states use a small spoken status icon. The Agents landing,
mode setting and upgrade card have been removed.
The unified list data and its diagnostics remain. See `open_rail/docs/04-screens.md`.

**Phase 1 conversation list and engine picker.** Phone and desktop share the
same saved activity projection, unread state and device-local
archive. Search includes archived chats. Pending and unknown deletes block
sending until a tombstone or rejection settles them; rejected work stays visible.
The 1.5.170 model picker opens directly; its Hermes filter lists agent rows
with small availability labels. The complete model catalog stays intact.
Agent selection opens an unsaved composer; first Send saves the conversation and
message together. Changing engines opens a fresh chat. Ordinary model changes
keep their current chat. The Templates page records these and restored Home as
implemented runtime patterns, without adding Candidate 07 templates.

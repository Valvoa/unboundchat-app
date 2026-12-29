# 07 · QA checklist

## Device matrix (check every surface you touch)
| Form | Size (logical px) | Platform(s) |
|---|---|---|
| Phone | 412×892, 393×852 | Android, iOS |
| Foldable closed / open | 344×882 / 884×1104 (fold and unfold live, while a chat is open) | Android |
| Tablet | 1180×820 and 820×1180 | Android, iPadOS |
| Desktop | 1440×900, 1280×800 | Windows, macOS, Linux |
| Desktop half | 720×900 (sidebar auto-collapses below 900) | Windows, macOS, Linux |

For every form, also check:
- light and dark;
- accents **deep-navy**, **amber** and **cyan** (the contrast stress cases);
- **Arabic** (RTL) and one long-string locale (Hungarian);
- text scale 1.3;
- reduced motion.

## Phase acceptance

**Foundations**
- [ ] `accentGradient` and `bubbleGradient` change with theme **and** accent. In light + amber the user bubble is light and the Send button is amber.
- [ ] Open corner renders on the composer, dialogs, profile card, state cards, approval, sync hero and Hermes card. It moves to top-start in RTL. The gap widens on composer focus.
- [ ] `PixelFx` bursts, trails and rain draw above everything, never intercept taps, and are fully skipped under reduced motion.
- [ ] The animated logo is pixel-identical to `logo.svg` at rest (overlay a screenshot diff at 48px and 300px).

**Shell & chat**
- [ ] List first-view stagger runs once per session. Swipe favorite/delete work, with Undo. Long-press and right-click menus open.
- [ ] Sidebar collapse: manual button, plus automatic below 900px. The collapsed rail shows 9 conversation tiles.
- [ ] Send sequence timing matches D1: bubble spring, trail, wait hop, (reasoning), word fade, cursor with spark, meta and actions.
- [ ] The send slot morphs mic → send → stop. The stop ring spins. Stop and regenerate work mid-stream.
- [ ] Tool toggles pulse and burst. The active tools note appears. Agent Mode shows the autonomy chip.
- [ ] Voice recording: waveform, timer, cancel, done.
- [ ] Code block copy and wrap. Reasoning auto-collapses after streaming. Image pixel dissolve. Approval approve/deny.
- [ ] Hermes: header, slash-command hints while typing "/", choice pills send messages.
- [ ] Model change trail lands on the pill, and the label wipes in.

**Core flows**
- [ ] Onboarding switches to two columns at ≥ 760px container width. Language selection re-renders the UI live, including RTL.
- [ ] The ⌘K / Ctrl K palette supports keyboard navigation.
- [ ] Desktop settings sub-pages navigate inside the pane. Choosing a rail category resets the pane.

**Settings / agent / Hermes / misc**
- [ ] A delegated run's approval appears in the parent chat and detail sheet;
      allow/deny affects that child only. Completed, foreign and expired
      children do not expose controls. Stop and account changes reject late
      decisions without showing approval success.
- [ ] Every row in docs/04 navigates to its surface. None are dead ends.
- [ ] Key validation busy scan, success burst, error shake.
- [ ] PIN wrong shake, success trail → burst → fade.
- [ ] Stats count-up re-runs when the range changes. The pixel chart builds column by column.
- [ ] Destructive dialogs require their confirmation (typing DELETE; the danger button styling).

## Accessibility
- [ ] Touch targets are ≥ 44px (icon buttons 40 with padding; composer tools 36 + 2px margin).
- [ ] Every icon-only button has a semantic label. Switches, checkboxes, radios and tabs expose their state.
- [ ] Focus rings (2px `accentBorder`) are visible for keyboard navigation on desktop.
- [ ] Accent-colored text uses `accentInk`. Status text sits on its matching container.
- [ ] Nothing important relies on motion alone. Streaming text, wait states and toggles read correctly with animations off.
- [ ] Toasts are announced (`SemanticsService.announce`). Error banners are live regions.

## Performance budgets
- [ ] The pixel field costs ≤ 1ms per frame on a mid-range Android device. Pause it offscreen.
- [ ] The particle overlay handles 120 simultaneous particles at 60fps.
- [ ] Streaming re-renders only the active message (use `ValueListenableBuilder` per message, not the whole list).

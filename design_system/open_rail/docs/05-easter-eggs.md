# 05 · Easter eggs

Every easter egg follows the same rules:
- **Decorative only.** It never changes data, except the developer-mode one, which reveals an existing hidden screen.
- **Never blocks input.** Effects draw on the pixel-FX overlay, which ignores pointer events.
- **Reduced motion:** particles are skipped. The toast still shows, so the discovery isn't lost.
- **Debounced:** the same egg can't re-fire within 3s.
- **Tracked:** fire an analytics-free local event `egg_found(id)` if you want an internal "found" counter. The prototype keeps a found list for its viewer only.

| ID | Name | Trigger | Effect | Toast (first time) |
|---|---|---|---|---|
| `logo` | Escape hatch | Press and hold any **interactive** logo (list header, sidebar, collapsed rail, onboarding, settings footer) for **600ms** | Logo scatter A6 + burst C1 (n 22) at the logo | "You found the escape hatch." (info, sparkles icon) |
| `hop` | Hop | Single tap or click on an interactive logo | Pixel hop A4. **Double-tap** replays the intro (A1 + A2) | none |
| `word` | Unbound | The composer draft or any search query becomes exactly `unbound` (case-insensitive, trimmed) | Rain C3 (n 80) + scatter on every mounted interactive logo | "Unbound." |
| `pull` | Overscroll | On the phone conversation list, while scrolled to the very top: pull down ≥ 110px (touch), or accumulate > 900px of upward wheel delta within 900ms (desktop wheel) | The logo slides into the pull gap, then rain C3 (n 50) | "Pixels escaping the bubble." |
| `version` | Developer mode | Tap **Version** in Settings › About 7 times | Taps 3–6 toast "{7−n} more taps to developer mode". The 7th sets the existing `devModeProvider = true` and plays rain C3 (n 60). This **reveals the existing Design token gallery row** under Data. Once on: "Developer mode is already on" | "Developer mode on. Design token gallery unlocked under Data." |
| `konami` | Prism | Hardware keyboard sequence ↑ ↑ ↓ ↓ ← → ← → B A (desktop, or tablets with a keyboard) | Temporarily steps through all 8 accents, **260ms each**, without persisting, then restores the user's accent. Rain C3 (n 70) | "Prism mode. Every accent, once." |
| `night` | Night owl | Open an empty chat between **00:00 and 04:59** local time | The greeting becomes "Still up, *Alex?*" and the subtitle "The models never sleep either. What is keeping you up?" | none |

## Implementation notes
- **Hook point:** put a single `EasterEggs` service in Riverpod exposing `trigger(id)`. It owns debouncing, the first-time toast (remember found IDs in shared prefs), and dispatches effects to `PixelFxOverlay`.
- **Logo long-press:** use `GestureDetector(onLongPressStart:)` with `kLongPressTimeout` overridden to 600ms via a `RawGestureDetector` + `LongPressGestureRecognizer(duration: 600ms)`. It must not conflict with the list header's other gestures; the logo has none.
- **Konami:** a `HardwareKeyboard.instance.addHandler` rolling buffer of the last 10 logical keys, active only while the app window has focus and no text field is focused.
- **Pull:** listen to `OverscrollNotification` on the list's `ScrollController`, accumulate negative overscroll, and reset on `ScrollEndNotification`. On Android use `StretchingOverscrollIndicator` so the pull feels native, and draw the logo in the exposed area.
- **Word:** compare the trimmed, lowercased text in the composer's and search field's `onChanged`.

# Presenting content in UnboundChat (guide for Hermes agents and bridges)

UnboundChat is a private messenger that connects to your self-hosted Hermes agent through the Hermes relay. This guide says what the app renders, so an agent, a cron job or a bridge script can present its output well. The same guidance goes to Hermes in the relay descriptor's `platform_hint`. You can also put it in a profile's `config.yaml` under `agent.platform_hints.relay` (see "Teaching your Hermes" at the end).

## Text

Messages render as Markdown with the same renderer the app uses for its own AI chats:

- headings, **bold**, *italic*, ~~strikethrough~~, `inline code`, links
- fenced code blocks, with a copy button and line wrapping
- tables, bullet (`-`, `*`, `+`) and numbered lists, task lists (`- [ ]`, `- [x]`), blockquotes, horizontal rules (`---`, `***`, `___`)
- math with `\( … \)` or `$…$` inline and `\[ … \]` for display. For `$…$`, put no space just after the first `$` or just before the second; the closing `$` cannot be followed by a digit, and the math cannot cross a line. Currency such as `$5 and $10` stays plain text.
- inline `<u>`, `<sub>`, `<sup>` and `<mark>` tags
- **collapsible sections**:

  ```
  <details>
  <summary>Sources and background</summary>

  Longer text, lists, links…

  </details>
  ```

  Put a blank line after `</summary>` and before `</details>`. `<details open>` starts expanded. Use collapsible sections to keep long background, sources or step-by-step detail out of the way instead of sending a second message.

Not rendered in Hermes chats, on purpose (privacy): images referenced by URL, Mermaid and SVG diagrams (they show as code). To show a picture or a file, send it as an attachment. Footnotes are not supported.

One message holds at most 4096 characters. For feeds and digests, send **one item per message** so each item gets its own buttons, reply and share actions.

## Buttons

End a message with a fenced code block whose language is `buttons`, containing JSON:

````
Hungary compensates diesel owners…

```buttons
[
  [{"text": "👍 Interesting", "send": "/news-feedback like 7f3a", "silent": true},
   {"text": "👎 Not for me",  "send": "/news-feedback dislike 7f3a", "silent": true}],
  [{"text": "Open the source", "url": "https://example.com/article"}]
]
```
````

- The value is an array of rows, and each row is an array of buttons. A flat array of buttons is one row.
- `text` is the label: 1–64 characters, one line. Emoji are fine.
- A **send** button (`"send": "…"`) sends that text back to Hermes as the user's reply to this message, exactly as if the user had typed it as a reply. A slash command runs normally: a plugin command runs its handler with no model turn, and a handler that returns nothing sends no answer. Plain text starts a normal agent turn, with the message it replies to as context.
- `"silent": true` (slash commands only) hides the user's reply in the chat and marks the pressed button with a check instead. Use it for feedback, ratings, "done" and similar state changes. Within a row, the most recently pressed button shows as selected.
- A **url** button (`"url": "https://…"`) opens the link in the browser. Only `http` and `https` are accepted.
- Limits: at most 4 buttons per row and 16 in total. `send` is at most 1000 characters.
- Buttons that send one of Hermes' built-in commands (for example `/approve`, `/yolo`, `/model`) ask the user to confirm the exact command first. Plugin and skill commands send in one tap.
- The block must be the last thing in the message. A malformed block is shown as an ordinary code block, and older app versions show it as code too, so the message stays readable.

## Scheduled jobs

A scheduled job's delivery shows as a normal Hermes message whose header carries a clock icon and the job's name, so pick short, human job names. The stock "Cronjob Response" header and the "To stop or manage this job" footer are removed automatically, so `cron.wrap_response` can stay on.

## Teaching your Hermes

Stock Hermes does not yet add the relay's `platform_hint` to its prompt. Until it does, add this to each profile's `config.yaml` that talks to UnboundChat:

```yaml
agent:
  platform_hints:
    relay:
      replace: >
        <the hint text from relay/src/presentation-hint.ts>
```

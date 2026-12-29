# Notices for bundled agent skills

Most skills in this directory are adapted from the bundled skills of Hermes
Agent by Nous Research (https://github.com/NousResearch/hermes-agent, commit
6f7a7991). They were modified for UnboundChat: tool references were adapted to
the app's tools and file mounts, terminal-only steps were removed or rewritten
(or the skill was limited to chats with a connected PC), and several Python
helper scripts were re-implemented in JavaScript. Each ported skill records its
original path in `manifest.json` and in its `metadata.unboundchat.source`
frontmatter, and keeps its original `author` and `license` fields.

Skills whose source is `unboundchat` were written for UnboundChat.

## Hermes Agent

```
MIT License

Copyright (c) 2025 Nous Research

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Third-party material inside ported skills

- **humanizer** — derived from blader/humanizer by Siqi Chen
  (https://github.com/blader/humanizer), MIT License, Copyright (c) 2025 Siqi
  Chen. The full license text is in `creative/humanizer/references/license.md`.
  Based on Wikipedia's "Signs of AI writing" (WikiProject AI Cleanup):
  Wikipedia contributors, Signs of AI writing, CC BY-SA 4.0
  (https://en.wikipedia.org/wiki/Wikipedia:Signs_of_AI_writing,
  https://creativecommons.org/licenses/by-sa/4.0/). The quotation, word lists
  and example passages taken from that page are partly shortened or changed, and
  stay under CC BY-SA 4.0.
- **baoyu-infographic** — from JimLiu/baoyu-skills v1.56.1
  (https://github.com/JimLiu/baoyu-skills) by 宝玉 (JimLiu), MIT License,
  Copyright (c) 2026 Jim Liu; the layout and style references are verbatim
  copies, only SKILL.md was adapted (first by Hermes Agent, then for
  UnboundChat).
- **architecture-diagram** — based on Cocoon AI's
  architecture-diagram-generator (https://github.com/Cocoon-AI/architecture-diagram-generator),
  MIT License, Copyright (c) 2025 Cocoon AI.
- **systematic-debugging**, **test-driven-development**,
  **requesting-code-review** — adapted by Hermes Agent from obra/superpowers
  (https://github.com/obra/superpowers), MIT License, Copyright (c) 2025 Jesse
  Vincent; requesting-code-review also credits MorAlekss.
- **requesting-code-review/references/review-lenses.md** — the review-lens
  technique from Hermes' `sdlc-review` skill by Jakub Wolniewicz (@frizikk)
  and Hermes Agent, MIT.
- **spike** — adapted from the GSD (Get Shit Done) `/gsd-spike` workflow,
  MIT, Copyright (c) 2025 Lex Christopherson
  (https://github.com/gsd-build/get-shit-done).
- **simplify-code** — inspired by Claude Code's `/simplify` command.
- **llm-wiki** — implements Andrej Karpathy's LLM Wiki pattern
  (https://gist.github.com/karpathy/442a6bf555914893e9891c11519de94f).
- **design-md** — describes Google's DESIGN.md specification
  (https://github.com/google-labs-code/design.md, Apache-2.0); no part of the
  specification or its CLI is included.
- **xlsx**, **docx**, **pdf**, **powerpoint** — each carried its own MIT
  LICENSE file (Copyright (c) 2026 Nous Research) with the same terms as
  Hermes Agent above.
- **email-inbox-triage**, **meeting-action-items**,
  **document-to-action-items**, **weekly-review-planning**,
  **product-price-monitor**, **competitor-news-monitor**, **github**, and the
  google-workspace daily brief — contributed to Hermes Agent by Ben Barclay
  (benbarclay).

The MIT License text below applies to the baoyu-infographic,
architecture-diagram, obra/superpowers and GSD material above, each under its
own copyright line:

```
MIT License

Copyright (c) 2026 Jim Liu
Copyright (c) 2025 Cocoon AI
Copyright (c) 2025 Jesse Vincent
Copyright (c) 2025 Lex Christopherson

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## browser-use

Browser workflow guidance, the bundled `web` skill and browser compaction
rules are adapted from browser-use (https://github.com/browser-use/browser-use),
pinned commit `c75e8476e26d18b7617643bc2ae082fae8eae431`. Sources: `browser_use/agent/system_prompts/`
(`system_prompt.md`, `system_prompt_anthropic_flash.md`), `agent/views.py`
and `agent/message_manager/service.py`. Adapted for UnboundChat tool calls,
manual secret fields, approvals and unknown-effect handling; no upstream
output protocol, automatic CAPTCHA handling or hidden reasoning requirement.

```
MIT License

Copyright (c) 2024 Gregor Zunic

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

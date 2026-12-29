// SPDX-License-Identifier: MIT
import cases from "../../test/fixtures/hermes_preview_cases.json";
import { describe, expect, it } from "vitest";
import { classifyOutboundNotification, isStockToolProgress, stockAnswerText } from "../src/notify-classifier";

// Copied from test/unit/features/chat/hermes_tool_activity_test.dart.
// Keep both suites comparable when the pinned stock grammar changes.
const first = "💻 terminal\n```\npython3 /opt/hermes-agent/run.py\n```";
const before = "📚 skill_view(['name'])\n{\"name\": \"pdf\"}\n💻 terminal\n```\nls -la\n```";
const progress = [
  "📚 skill_view(['name'])\n{\"name\": \"pdf\"}",
  first,
  first + "\n```\npython3 /opt/hermes-agent/read.py\n```\n```\npdfinfo /tmp/relay_media_example1.pdf && pdftotext\n```\n```\nuv run --with pypdf --with pdfplumber python3 -\n```",
  "💻 terminal\n```\ncd /tmp \\\n  && ls -la\n```",
  "✍️ write_file(['content'])\n" + String.raw`{"content": "line1\nline2"}`,
  "📚 skill_view(['name'])\n{\"name\": \"pdf\"}\n💻 terminal\n```\npython3 /opt/hermes-agent/data/profiles/example/extract.py\n```\n📖 read_file(['path', 'limit'])\n{\"path\": \"/tmp/relay_media_example2.pdf\", \"limit\": 180}\n📋 todo(['merge', 'todos'])\n{\"merge\": true, \"todos\": [{\"id\": \"files\", \"content\": \"Входящий PDF example2.pdf получен, текст извлечён: список вымышленных рек.\", \"status\": \"in_progress\"}]}",
  before,
  before + "\n📖 read_file(['path'])\n{\"path\": \"/tmp/a.pdf\"}\n📋 todo(['merge'])\n{\"merge\": true}",
  "🔍 web_search(['query']) (×3)",
  "📖 read_file(['path'])\n{\"path\": \"/tmp/a\"} (×2)",
  "📚 Listing skills", "🔍 Searching the web for cats",
];
const acks = [
  "✅ Approved once", "✅ Approved for session", "✅ Approved permanently",
  "🔒 Always approve", "Resolved", "❌ Denied", "❌ Cancelled",
  "⌛ Approval expired — no command was waiting.",
  "⌛ That prompt is no longer waiting for an answer. Send your reply as a normal message.",
  "✏️ Type your answer:",
  "⏳ Working — 6 min — iteration 12/50, terminal",
  "⚠️ No activity for 5 min. If the agent does not respond soon, it will be timed out in 10 min. You can continue waiting or use /reset.",
  "⛔ /reset is admin-only here. Ask an admin.", "⏳ Working — 6 min",
];
const answers = [
  "✅ Играть в видеоигры (Recommended)",
  "🔍 Here is what I found: the river list is in the PDF.",
  "PDF дошёл, содержимое читается ✅\n\nВнутри — список вымышленных рек:\n- блоки «Северные–южные» и «Восточные–западные».",
  "## 📋 Plan\n\n1. Read the file\n2. Summarise it",
  "📖 Reading is fun, and so is writing.",
  "Here is the script:\n```python\nprint(1)\n```", "💻 Let me run that for you.", "🎉",
  "💻 terminal\n```bash\nls -la\n```", "```\nls -la\n```",
  "📚 skill_view(['name'])\n{\"name\": \"pdf\"}\nHere is what I learned from the skill.\nIt explains how to read a PDF.",
  "⚙️ tip", "❌ Denied\nand here is why",
  "I used web_search and terminal to find the answer.",
];

describe("stock plaintext notification classifier", () => {
  it.each(progress)("stock tool progress is silent: %s", (content) => {
    expect(isStockToolProgress(content)).toBe(true);
    expect(classifyOutboundNotification({ op: "send", content })).toBe("silent");
  });
  it.each(acks)("stock lifecycle ack is silent: %s", (content) => {
    expect(classifyOutboundNotification({ op: "send", content })).toBe("silent");
  });
  it.each(answers)("ordinary or uncertain text is final: %s", (content) => {
    expect(classifyOutboundNotification({ op: "send", content })).toBe("final");
  });
  it.each(["⚙️ plugin_tool()", "👩‍💻 terminal\n```\nls\n```", "video video_generate...", '🔍 web_search: "cats"', '💻 terminal\n```\nls\n``` (×2)'])("accepts other stock shapes: %s", (content) => {
    expect(classifyOutboundNotification({ op: "send", content })).toBe("silent");
  });
  it("matches app drafts and preserves explicit media mute", () => {
    expect(classifyOutboundNotification({ op: "send", content: "💻 terminal\n```\nls" })).toBe("silent");
    expect(classifyOutboundNotification({ op: "send_media", content: "📚 Listing skills" })).toBe("final");
    expect(classifyOutboundNotification({ op: "send_media", metadata: { notify: false } })).toBe("silent");
    expect(classifyOutboundNotification({ op: "send", content: "📚 Listing skills", metadata: { job_id: "news" } })).toBe("silent");
  });
});

for (const entry of cases) {
  it(`shared answer rule: ${entry.name}`, () => {
    const op = entry.kind === "prompt" ? "prompt" : entry.kind === "media" ? "send_media" : "send";
    expect(classifyOutboundNotification({ op, content: entry.content })).toBe(entry.expectedClass);
  });
}

it("forcing metadata cannot turn machinery into an answer", () => {
  for (const metadata of [{ notify: true }, { job_id: "news" }]) {
    for (const content of ["💻 terminal()", "💬 Checking.", "✅ Approved once"]) {
      expect(classifyOutboundNotification({ op: "send", content, metadata })).toBe("silent");
    }
  }
});

it("groups mixed weak tool shapes as the app's prose", () => {
  expect(stockAnswerText("💻 terminal()\nFirst answer.\n📖 Reading\nSecond answer."))
    .toBe("First answer.\n📖 Reading\nSecond answer.");
});

// SPDX-License-Identifier: MIT
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { notificationPreview } from "../../relay/src/notification-preview";

// Use the relay's real rules as an independent oracle, outside the connector's
// TypeScript project (the relay has its own Cloudflare type environment).
const source = "**Preview** cross-stack-private-preview " + "small words 😀 ".repeat(30);
const preview = notificationPreview("test", "Agent chat", {
  storageVersion: 1, fallbackText: source, rich: { textFormat: "markdown" },
});
writeFileSync(join(process.argv[2]!, "preview-rules.json"), JSON.stringify({ source, preview }), { mode: 0o600 });

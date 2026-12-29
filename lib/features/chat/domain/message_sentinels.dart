// SPDX-License-Identifier: MIT
const agentAttachmentOnlyMessageSentinel = '[agent:attachment-only]';

bool isAttachmentOnlyMessageContent(String content) {
  return content == agentAttachmentOnlyMessageSentinel ||
      content == '[Image attached]' ||
      content == '[Document attached]' ||
      content == '[Files attached]' ||
      content == '[Voice message]';
}

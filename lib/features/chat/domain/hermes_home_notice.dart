// SPDX-License-Identifier: MIT
/// Stock Hermes sends this as a separate first-contact platform notice.
/// Match its complete English template only; quotations, other platforms,
/// partial notices and ordinary answers remain visible.
const stockHermesRelayHomeNotice =
    '📬 No home channel is set for Relay. A home channel is where Hermes '
    'delivers cron job results and cross-platform messages.\n\n'
    'Type /sethome to make this chat your home channel, or ignore to skip.';

bool isStockHermesHomeNotice(String content) {
  final text = content.trim().replaceAll('\r\n', '\n');
  return text == stockHermesRelayHomeNotice ||
      text == stockHermesRelayHomeNotice.replaceAll('\n\n', ' ');
}

// SPDX-License-Identifier: MIT
import '../../hermes/hermes_messenger.dart' show hermesLimitedCopyMarker;
import 'hermes_cron_delivery.dart';
import 'hermes_message_buttons.dart';
import 'hermes_tool_activity.dart';

/// Uses the transcript's stock grammar before Markdown collapses its lines.
/// User messages bypass this: quoting a tool call is still a user's message.
String hermesPreviewEnvelope(String content) {
  if (content.startsWith(hermesLimitedCopyMarker)) {
    content = content.substring(hermesLimitedCopyMarker.length);
  }
  content = parseHermesCronDelivery(content)?.body ?? content;
  content = parseHermesMessageButtons(content)?.body ?? content;
  return content;
}

/// Assistant words only, excluding the transcript's stock progress forms.
String hermesPreviewBody(String content, {bool continuesTerminal = false}) {
  content = hermesPreviewEnvelope(content);
  if (parseHermesLifecycleAck(content) != null) return '';
  return (parseHermesToolActivity(
            content,
            continuesTerminal: continuesTerminal,
          )?.proseText ??
          content)
      .split('\n')
      .where((line) => !line.trim().startsWith('💬 '))
      .join('\n');
}

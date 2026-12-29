// SPDX-License-Identifier: MIT
import 'hermes_cron_delivery.dart';
import 'ui_blocks/ui_blocks_plain_text.dart';
import 'hermes_message_buttons.dart';

/// The words of a Hermes assistant message as a reader sees them.
///
/// Strips the stock cron wrapper, then a trailing buttons block. Every
/// surface that quotes an assistant message (reply previews, the composer's
/// reply banner) uses this so none of them shows transport markup.
String hermesAssistantDisplayText(String content) {
  final withoutCron = parseHermesCronDelivery(content)?.body ?? content;
  return uiBlocksToPlainText(
    parseHermesMessageButtons(withoutCron)?.body ?? withoutCron,
    style: UiPlainTextStyle.plain,
    omitInvalid: true,
  );
}

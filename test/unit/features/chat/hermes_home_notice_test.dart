// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_home_notice.dart';
import 'package:unboundchat/features/chat/domain/conversation_unread.dart';
import 'package:unboundchat/features/chat/domain/hermes_notification_preview.dart';

void main() {
  test('matches only the complete stock Relay notice', () {
    for (final text in [
      stockHermesRelayHomeNotice,
      stockHermesRelayHomeNotice.replaceAll('\n\n', ' '),
      '  ${stockHermesRelayHomeNotice.replaceAll('\n', '\r\n')}\r\n',
    ]) {
      expect(isStockHermesHomeNotice(text), isTrue);
      expect(ConversationUnread.hermesHasVisibleContent(text), isFalse);
      expect(
        buildHermesNotificationPreview(
          inboundAssistant: true,
          title: 'Agent',
          text: text,
        ),
        isNull,
      );
    }
    for (final text in [
      'Answer',
      stockHermesRelayHomeNotice.substring(0, 80),
      stockHermesRelayHomeNotice.replaceAll('Relay.', 'Telegram.'),
      '> $stockHermesRelayHomeNotice',
      '$stockHermesRelayHomeNotice\n\nA real answer',
      'Quoted notice: $stockHermesRelayHomeNotice',
    ]) {
      expect(isStockHermesHomeNotice(text), isFalse, reason: text);
      expect(ConversationUnread.hermesHasVisibleContent(text), isTrue);
    }
    expect(
      ConversationUnread.hermesHasVisibleContent(
        stockHermesRelayHomeNotice,
        hasPrompt: true,
      ),
      isTrue,
    );
    expect(
      ConversationUnread.hermesHasVisibleContent(
        stockHermesRelayHomeNotice,
        hasMedia: true,
      ),
      isTrue,
    );
  });
}

// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/cloud/cloud_grant_failure.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  test('operation failures are exceptions with stable diagnostic codes', () {
    final failures = <Object, String>{
      const HermesBindingCancelledException('binding_retired'):
          AppErrorCode.asyncOperationCancelled,
      const HermesMailboxDeletedException(): AppErrorCode.mailboxDeleted,
      const ConversationListFieldsInvalidException():
          AppErrorCode.conversationListFieldsInvalid,
      const HermesTurnInterruptedException():
          AppErrorCode.hermesTurnInterrupted,
      const HermesPushUnavailableException():
          AppErrorCode.hermesPushUnavailable,
      ProtocolStateLimitException(): AppErrorCode.e2eProtocolStateFull,
      MailboxAuthException('forbidden'): AppErrorCode.hermesMailboxAuthRejected,
      const CloudGrantVerificationFailure(): AppErrorCode.asyncReadFailed,
    };
    for (final entry in failures.entries) {
      expect(entry.key, isA<Exception>());
      final retainsFormat =
          entry.key is MailboxAuthException ||
          entry.key is ProtocolStateLimitException ||
          entry.key is HermesBindingCancelledException ||
          entry.key is HermesMailboxDeletedException;
      expect(
        entry.key,
        retainsFormat ? isA<FormatException>() : isNot(isA<FormatException>()),
      );
      expect(entry.key, isNot(isA<Error>()));
      expect((entry.key as LoggableError).errorCode, entry.value);
    }
    expect(
      const HermesBindingCancelledException(
        'binding_retired',
      ).fields['reason']?.encoded,
      'binding_retired',
    );
  });
}

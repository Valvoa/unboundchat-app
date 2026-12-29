// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('relay clock offset is bounded and challenge lifetime stays capped', () {
    for (final now in [40000, 99000, 100000, 101000, 159999]) {
      checkMailboxChallengeTime(100000, 160000, now);
    }
    for (final now in [39999, 160001]) {
      expect(
        () => checkMailboxChallengeTime(100000, 160000, now),
        throwsA(
          isA<MailboxAuthException>().having(
            (e) => e.reason,
            'reason',
            'challenge_clock_skew',
          ),
        ),
      );
    }
    expect(
      () => checkMailboxChallengeTime(100000, 160000, 160000),
      throwsA(isA<MailboxAuthException>()),
    );
    for (final expires in [99999, 100000, 160001]) {
      expect(
        () => checkMailboxChallengeTime(100000, expires, 100000),
        throwsA(
          isA<MailboxAuthException>().having(
            (e) => e.reason,
            'reason',
            'challenge_lifetime_invalid',
          ),
        ),
      );
    }
  });

  test('relay time caps the local session at ten minutes from challenge', () {
    final clock = MailboxAuthClock(100000, 160000);
    expect(clock.sessionDeadline(700900), 700000);
    expect(clock.sessionDeadline(500000), 500000);
    for (final expires in [100000, 760001]) {
      expect(
        () => clock.sessionDeadline(expires),
        throwsA(isA<MailboxAuthException>()),
      );
    }
    expect(
      () => MailboxAuthClock(100000, 100000).sessionDeadline(700000),
      throwsA(isA<MailboxAuthException>()),
    );
  });

  for (final reason in [
    'challenge_clock_skew',
    'challenge_lifetime_invalid',
    'session_lifetime_invalid',
    'origin_mismatch',
    'binding_mismatch',
    'endpoint_mismatch',
    'device_not_member',
    'signature_invalid',
    'challenge_replayed',
    'challenge_expired',
    'membership_changed',
    'account_rejected',
    'provisional_connector_required',
    'PRIVATE-RELAY-CONTENT',
  ]) {
    test('open_mailbox_auth logs only the safe reason for $reason', () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      e2eConnectDegraded(
        'open_mailbox_auth',
        MailboxAuthException(
          reason,
          relayCode: 'unauthenticated',
          closeCode: 4401,
        ),
        'gw-private',
      );
      final line = logs.single;
      expect(line, contains('stage=open_mailbox_auth'));
      expect(line, contains('errorCode=hermes_mailbox_auth_rejected'));
      expect(line, contains('relayCode=unauthenticated'));
      expect(line, contains('closeCode=4401'));
      expect(line, contains('reason=${mailboxAuthReason(reason)}'));
      expect(line, isNot(contains('PRIVATE-RELAY-CONTENT')));
      expect(line, isNot(contains('gw-private')));
    });
  }

  test('blob proof deadlines stay 1 ms inside the relay 60 s cap', () {
    expect(blobProofDeadline(1000, 1000000), 1000 + 60000 - 1);
    // A session ending sooner still wins.
    expect(blobProofDeadline(1000, 30000), 30000);
  });
}

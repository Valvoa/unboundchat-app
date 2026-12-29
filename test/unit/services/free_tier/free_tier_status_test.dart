// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';

void main() {
  group('FreeTierStatus', () {
    group('fromJson', () {
      test('parses complete JSON', () {
        final status = FreeTierStatus.fromJson({
          'messages_used': 3,
          'messages_limit': 10,
          'cost_usd': 0.05,
          'cost_limit': 0.50,
          'is_exhausted': false,
          'available': true,
          'resets_at': '2026-07-13T00:00:00Z',
        });
        expect(status.messagesUsed, 3);
        expect(status.messagesLimit, 10);
        expect(status.costUsd, 0.05);
        expect(status.costLimit, 0.50);
        expect(status.isExhausted, isFalse);
        expect(status.availability, FreeTierAvailability.available);
        expect(status.resetsAt, DateTime.utc(2026, 7, 13));
      });

      test('uses defaults for missing fields', () {
        final status = FreeTierStatus.fromJson({});
        expect(status.messagesUsed, 0);
        expect(status.messagesLimit, 10);
        expect(status.costUsd, 0);
        expect(status.costLimit, 0.20);
        expect(status.isExhausted, isFalse);
        expect(status.availability, FreeTierAvailability.available);
        expect(status.resetsAt, isNull);
      });

      test('marks an unavailable server response unavailable', () {
        final status = FreeTierStatus.fromJson({'available': false});

        expect(status.availability, FreeTierAvailability.unavailable);
      });

      test('rejects an invalid resets_at timestamp', () {
        expect(
          () => FreeTierStatus.fromJson({'resets_at': 'not-a-date'}),
          throwsFormatException,
        );
      });

      test('handles int cost_usd via num', () {
        final status = FreeTierStatus.fromJson({
          'cost_usd': 1,
          'cost_limit': 2,
        });
        expect(status.costUsd, 1.0);
        expect(status.costLimit, 2.0);
      });
    });

    group('messagesRemaining', () {
      test('calculates remaining correctly', () {
        const status = FreeTierStatus(
          messagesUsed: 3,
          messagesLimit: 10,
          costUsd: 0,
          isExhausted: false,
        );
        expect(status.messagesRemaining, 7);
      });

      test('clamps to zero when over limit', () {
        const status = FreeTierStatus(
          messagesUsed: 15,
          messagesLimit: 10,
          costUsd: 0,
          isExhausted: true,
        );
        expect(status.messagesRemaining, 0);
      });

      test('clamps to limit when used is negative', () {
        const status = FreeTierStatus(
          messagesUsed: -5,
          messagesLimit: 10,
          costUsd: 0,
          isExhausted: false,
        );
        expect(status.messagesRemaining, 10);
      });
    });

    group('hasMessagesRemaining', () {
      test('true when not exhausted and has remaining', () {
        const status = FreeTierStatus(
          messagesUsed: 3,
          messagesLimit: 10,
          costUsd: 0,
          isExhausted: false,
        );
        expect(status.hasMessagesRemaining, isTrue);
      });

      test('false when exhausted', () {
        const status = FreeTierStatus(
          messagesUsed: 3,
          messagesLimit: 10,
          costUsd: 0,
          isExhausted: true,
        );
        expect(status.hasMessagesRemaining, isFalse);
      });

      test('false when no remaining', () {
        const status = FreeTierStatus(
          messagesUsed: 10,
          messagesLimit: 10,
          costUsd: 0,
          isExhausted: false,
        );
        expect(status.hasMessagesRemaining, isFalse);
      });
    });

    group('zero factory', () {
      test('creates zeroed status', () {
        final status = FreeTierStatus.zero();
        expect(status.messagesUsed, 0);
        expect(status.costUsd, 0);
        expect(status.isExhausted, isFalse);
        expect(status.hasMessagesRemaining, isTrue);
        expect(status.availability, FreeTierAvailability.available);
      });
    });

    test('unknown factory is distinguishable from zero usage', () {
      final status = FreeTierStatus.unknown();

      expect(status.messagesUsed, 0);
      expect(status.hasMessagesRemaining, isTrue);
      expect(status.availability, FreeTierAvailability.unknown);
    });

    group('toString', () {
      test('includes usage and cost info', () {
        const status = FreeTierStatus(
          messagesUsed: 3,
          messagesLimit: 10,
          costUsd: 0.05,
          costLimit: 0.50,
          isExhausted: false,
        );
        final str = status.toString();
        expect(str, contains('3/10'));
        expect(str, contains('0.05'));
        expect(str, contains('availability: FreeTierAvailability.available'));
      });
    });
  });
}

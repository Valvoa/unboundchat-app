// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';

void main() {
  group('GoogleContactRecipientCandidate.toJson', () {
    test(
      'phone-only candidate exposes phone_numbers and omits primary_email',
      () {
        const candidate = GoogleContactRecipientCandidate(
          accountId: 1,
          contactItemUuid: 'contact-item-phone-only',
          displayName: 'Phone Only Candidate',
          emailAliases: [],
          phoneCount: 1,
          phoneNumbers: ['+1 555-123-4567'],
        );

        final json = candidate.toJson();

        expect(json['phone_numbers'], ['+1 555-123-4567']);
        expect(json.containsKey('primary_email'), isFalse);
        expect(json['email_aliases'], isEmpty);
        expect(json['email_alias_count'], 0);
      },
    );

    test('email candidate keeps primary_email and phone_numbers key', () {
      const candidate = GoogleContactRecipientCandidate(
        accountId: 1,
        contactItemUuid: 'contact-item-email',
        displayName: 'Email Candidate',
        emailAliases: ['email.candidate@example.com'],
        phoneCount: 0,
      );

      final json = candidate.toJson();

      expect(json['primary_email'], 'email.candidate@example.com');
      expect(json['phone_numbers'], isEmpty);
      expect(json.containsKey('phone_numbers'), isTrue);
    });

    test('candidate with both email and phone exposes both fields', () {
      const candidate = GoogleContactRecipientCandidate(
        accountId: 2,
        contactItemUuid: 'contact-item-both',
        displayName: 'Both Candidate',
        emailAliases: ['both.candidate@example.com'],
        phoneCount: 1,
        phoneNumbers: ['+1 555-999-0000'],
      );

      final json = candidate.toJson();

      expect(json['primary_email'], 'both.candidate@example.com');
      expect(json['phone_numbers'], ['+1 555-999-0000']);
    });
  });
}

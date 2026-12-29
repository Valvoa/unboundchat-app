// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:unboundchat/features/connectors/data/google/google_connector_contacts_search_client.dart';

void main() {
  group('googleContactMetadataFromApi', () {
    test('keeps a phone-only contact when it has a display name', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/phone-only-contact',
          names: [google_people.Name(displayName: 'Phone Only Contact')],
          phoneNumbers: [
            google_people.PhoneNumber(canonicalForm: '+1 555-123-4567'),
          ],
        ),
      );

      expect(contact, isNotNull);
      expect(contact!.emailAddresses, isEmpty);
      expect(contact.phoneNumbers, ['+1 555-123-4567']);
      expect(contact.primaryEmail, isNull);
      expect(contact.displayName, 'Phone Only Contact');
    });

    test('drops a contact with neither email nor phone', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/no-handles-contact',
          names: [google_people.Name(displayName: 'No Handles Contact')],
        ),
      );

      expect(contact, isNull);
    });

    test('drops a phone-only contact with no usable display name', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/nameless-phone-contact',
          phoneNumbers: [
            google_people.PhoneNumber(canonicalForm: '+1 555-987-6543'),
          ],
        ),
      );

      expect(contact, isNull);
    });

    test('keeps an email-only contact as before (no phone numbers)', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/email-only-contact',
          names: [google_people.Name(displayName: 'Email Only Contact')],
          emailAddresses: [
            google_people.EmailAddress(value: 'email.only@example.com'),
          ],
        ),
      );

      expect(contact, isNotNull);
      expect(contact!.emailAddresses, ['email.only@example.com']);
      expect(contact.phoneNumbers, isEmpty);
      expect(contact.primaryEmail, 'email.only@example.com');
    });

    test('prefers canonicalForm over value when sanitizing phone numbers', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/canonical-phone-contact',
          names: [google_people.Name(displayName: 'Canonical Phone Contact')],
          phoneNumbers: [
            google_people.PhoneNumber(
              value: '(555) 123-4567 ext. junk',
              canonicalForm: '+15551234567',
            ),
          ],
        ),
      );

      expect(contact, isNotNull);
      expect(contact!.phoneNumbers, ['+15551234567']);
    });

    test('rejects junk phone values that are not phone-shaped', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/junk-phone-contact',
          names: [google_people.Name(displayName: 'Junk Phone Contact')],
          phoneNumbers: [google_people.PhoneNumber(value: 'call me maybe')],
        ),
      );

      // No email, and the only phone is rejected by sanitization, so the
      // contact has neither usable handle.
      expect(contact, isNull);
    });

    test('rejects phone values longer than 32 characters', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/long-phone-contact',
          names: [google_people.Name(displayName: 'Long Phone Contact')],
          emailAddresses: [
            google_people.EmailAddress(value: 'long.phone@example.com'),
          ],
          phoneNumbers: [google_people.PhoneNumber(value: '1' * 33)],
        ),
      );

      expect(contact, isNotNull);
      expect(contact!.phoneNumbers, isEmpty);
    });

    test('dedupes phone numbers by digit signature', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/dedupe-phone-contact',
          names: [google_people.Name(displayName: 'Dedupe Phone Contact')],
          phoneNumbers: [
            google_people.PhoneNumber(canonicalForm: '+1 (555) 123-4567'),
            google_people.PhoneNumber(canonicalForm: '+15551234567'),
          ],
        ),
      );

      expect(contact, isNotNull);
      expect(contact!.phoneNumbers, hasLength(1));
    });

    test('bounds sanitized phone numbers to 5', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/many-phone-contact',
          names: [google_people.Name(displayName: 'Many Phone Contact')],
          phoneNumbers: List.generate(
            8,
            (index) => google_people.PhoneNumber(
              canonicalForm: '+1555000${1000 + index}',
            ),
          ),
        ),
      );

      expect(contact, isNotNull);
      expect(contact!.phoneNumbers, hasLength(5));
    });

    test('drops a deleted person even when handles are present', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/deleted-contact',
          metadata: google_people.PersonMetadata(deleted: true),
          names: [google_people.Name(displayName: 'Deleted Contact')],
          emailAddresses: [
            google_people.EmailAddress(value: 'deleted.contact@example.com'),
          ],
        ),
      );

      expect(contact, isNull);
    });
  });

  group('GoogleContactMetadata.toSyncItem phone metadata', () {
    test('includes phoneNumbers and omits primaryEmail when phone-only', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/sync-item-phone-only',
          names: [google_people.Name(displayName: 'Sync Item Phone Only')],
          phoneNumbers: [
            google_people.PhoneNumber(canonicalForm: '+1 555-222-3333'),
          ],
        ),
      );

      final item = contact!.toSyncItem();
      expect(item.metadata?['phoneNumbers'], ['+1 555-222-3333']);
      expect(item.metadata?.containsKey('primaryEmail'), isFalse);
    });

    test('includes primaryEmail and omits phoneNumbers when email-only', () {
      final contact = googleContactMetadataFromApi(
        google_people.Person(
          resourceName: 'people/sync-item-email-only',
          names: [google_people.Name(displayName: 'Sync Item Email Only')],
          emailAddresses: [
            google_people.EmailAddress(value: 'sync.item@example.com'),
          ],
        ),
      );

      final item = contact!.toSyncItem();
      expect(item.metadata?['primaryEmail'], 'sync.item@example.com');
      expect(item.metadata?.containsKey('phoneNumbers'), isFalse);
    });
  });
}

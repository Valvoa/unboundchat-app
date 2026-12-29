// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_consent_l10n.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

void main() {
  group('googleConnectorConsentCopy', () {
    final l10n = AppLocalizationsEn();

    test('maps read operations to action-scoped read consent copy', () {
      final copy = googleConnectorConsentCopy(
        l10n,
        GoogleConnectorOperation.gmailMetadataList,
      );

      expect(copy.title, 'Allow Gmail read access');
      expect(
        copy.body,
        contains('list Gmail messages and metadata without email body text'),
      );
      expect(copy.body, contains('does not enable background sync'));
      expect(copy.body, contains('automatic export'));
      expect(copy.body, contains('unrestricted account access'));
      expect(copy.body, isNot(contains('write or send action')));
    });

    test('describes Calendar discovery as read-only calendar listing', () {
      final copy = googleConnectorConsentCopy(
        l10n,
        GoogleConnectorOperation.calendarListRead,
      );

      expect(copy.title, 'Allow Google Calendar read access');
      expect(
        copy.body,
        l10n.googleConnectorConsentReadBody(
          'list your Google calendars with their names and your access level',
        ),
      );
    });

    test('maps write and send operations to user-initiated copy', () {
      final copy = googleConnectorConsentCopy(
        l10n,
        GoogleConnectorOperation.driveFileWrite,
      );

      expect(copy.title, 'Allow Google Drive write or send access');
      expect(
        copy.body,
        contains('only after you start this write or send action'),
      );
      expect(
        copy.body,
        contains('create or update Google Drive files for this action'),
      );
      expect(copy.body, contains('does not enable background sync'));
      expect(copy.body, contains('automatic export'));
      expect(copy.body, contains('unrestricted changes'));
    });

    test('keeps draft and send Gmail copy distinct', () {
      final draftCopy = googleConnectorConsentCopy(
        l10n,
        GoogleConnectorOperation.gmailDraftCreate,
      );
      final sendCopy = googleConnectorConsentCopy(
        l10n,
        GoogleConnectorOperation.gmailSend,
      );

      expect(draftCopy.body, contains('create Gmail drafts for this action'));
      expect(sendCopy.body, contains('send Gmail messages for this action'));
      expect(draftCopy.body, isNot(sendCopy.body));
    });

    test('returns localized copy for every operation without scope URLs', () {
      for (final operation in GoogleConnectorOperation.values) {
        final copy = googleConnectorConsentCopy(l10n, operation);

        expect(copy.title, isNotEmpty);
        expect(copy.body, isNotEmpty);
        expect(copy.title, isNot(contains('https://')));
        expect(copy.body, isNot(contains('https://')));
        if (operation.requiresUserInitiatedWriteOrSend) {
          expect(copy.title, contains('write or send'));
          expect(copy.body, contains('only after you start'));
        } else {
          expect(copy.title, contains('read access'));
          expect(copy.body, isNot(contains('only after you start')));
        }
      }
    });
  });
}

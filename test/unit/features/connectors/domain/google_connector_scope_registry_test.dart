// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';

void main() {
  group('Google connector scope registry', () {
    test('defines one least-privilege group for each planned operation', () {
      expect(
        googleConnectorScopeRegistry.map((group) => group.operation),
        unorderedEquals(GoogleConnectorOperation.values),
      );

      final registeredScopes = googleConnectorScopeRegistry
          .expand((group) => group.requiredScopes)
          .toList(growable: false);

      expect(
        registeredScopes,
        containsAll(const [
          google_drive.DriveApi.driveMetadataReadonlyScope,
          google_drive.DriveApi.driveReadonlyScope,
          google_drive.DriveApi.driveFileScope,
          google_gmail.GmailApi.gmailMetadataScope,
          google_gmail.GmailApi.gmailReadonlyScope,
          google_gmail.GmailApi.gmailComposeScope,
          google_gmail.GmailApi.gmailSendScope,
          google_calendar.CalendarApi.calendarEventsReadonlyScope,
          google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
          google_calendar.CalendarApi.calendarEventsScope,
          google_people.PeopleServiceApi.contactsReadonlyScope,
        ]),
      );

      expect(
        registeredScopes,
        isNot(contains(google_drive.DriveApi.driveScope)),
      );
      expect(
        registeredScopes,
        isNot(contains(google_gmail.GmailApi.mailGoogleComScope)),
      );
      expect(
        registeredScopes,
        isNot(contains(google_gmail.GmailApi.gmailModifyScope)),
      );
      expect(
        registeredScopes,
        isNot(contains(google_calendar.CalendarApi.calendarScope)),
      );
      expect(
        registeredScopes,
        isNot(contains(google_people.PeopleServiceApi.contactsScope)),
      );
    });

    test('keeps write and send operations separate from read operations', () {
      final writeOrSendOperations = GoogleConnectorOperation.values
          .where((operation) => operation.isWriteOrSend)
          .toList(growable: false);

      expect(
        writeOrSendOperations,
        unorderedEquals(const [
          GoogleConnectorOperation.driveFileWrite,
          GoogleConnectorOperation.gmailDraftCreate,
          GoogleConnectorOperation.gmailSend,
          GoogleConnectorOperation.calendarEventsWrite,
        ]),
      );

      for (final operation in writeOrSendOperations) {
        expect(operation.requiresUserInitiatedWriteOrSend, isTrue);
      }

      final readOperations = GoogleConnectorOperation.values
          .where((operation) => !operation.isWriteOrSend)
          .toList(growable: false);
      for (final operation in readOperations) {
        expect(operation.requiresUserInitiatedWriteOrSend, isFalse);
      }
    });

    test('reports required and missing scopes for multiple operations', () {
      final result = checkRequiredGoogleConnectorScopes(
        grantedScopes: const [
          '  ${google_drive.DriveApi.driveMetadataReadonlyScope}  ',
          '${google_gmail.GmailApi.gmailMetadataScope}\n'
              '${google_gmail.GmailApi.gmailReadonlyScope}',
          google_drive.DriveApi.driveMetadataReadonlyScope,
        ],
        operations: const [
          GoogleConnectorOperation.driveMetadataList,
          GoogleConnectorOperation.gmailContentRead,
          GoogleConnectorOperation.calendarEventsRead,
        ],
      );

      expect(result.requiredScopes, const [
        google_drive.DriveApi.driveMetadataReadonlyScope,
        google_gmail.GmailApi.gmailReadonlyScope,
        google_calendar.CalendarApi.calendarEventsReadonlyScope,
      ]);
      expect(result.missingScopes, const [
        google_calendar.CalendarApi.calendarEventsReadonlyScope,
      ]);
      expect(result.hasRequiredScopes, isFalse);
    });

    test('Calendar discovery requires its own least-privilege read scope', () {
      const operation = GoogleConnectorOperation.calendarListRead;
      expect(operation.product, GoogleConnectorProduct.calendar);
      expect(operation.isWriteOrSend, isFalse);
      expect(operation.requiredScopes, [
        google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
      ]);
      for (final scope in [
        google_calendar.CalendarApi.calendarScope,
        google_calendar.CalendarApi.calendarEventsReadonlyScope,
        google_calendar.CalendarApi.calendarEventsScope,
      ]) {
        expect(
          hasRequiredGoogleConnectorScopes(
            grantedScopes: [scope],
            operation: operation,
          ),
          isFalse,
        );
      }
    });

    test('requires exact operation scopes instead of broader substitutes', () {
      expect(
        hasRequiredGoogleConnectorScopes(
          grantedScopes: const [google_drive.DriveApi.driveScope],
          operation: GoogleConnectorOperation.driveContentRead,
        ),
        isFalse,
      );

      expect(
        hasRequiredGoogleConnectorScopes(
          grantedScopes: const [google_gmail.GmailApi.gmailComposeScope],
          operation: GoogleConnectorOperation.gmailSend,
        ),
        isFalse,
      );

      expect(
        hasRequiredGoogleConnectorScopes(
          grantedScopes: const [google_gmail.GmailApi.gmailSendScope],
          operation: GoogleConnectorOperation.gmailDraftCreate,
        ),
        isFalse,
      );

      expect(
        hasRequiredGoogleConnectorScopes(
          grantedScopes: const [google_drive.DriveApi.driveReadonlyScope],
          operation: GoogleConnectorOperation.driveContentRead,
        ),
        isTrue,
      );
    });

    test('keeps Gmail readonly operation free of write and mailbox scopes', () {
      final group = googleConnectorScopeGroupForOperation(
        GoogleConnectorOperation.gmailContentRead,
      );

      expect(group.product, GoogleConnectorProduct.gmail);
      expect(group.requiredScopes, const [
        google_gmail.GmailApi.gmailReadonlyScope,
      ]);
      expect(group.isWriteOrSend, isFalse);
      expect(group.requiresUserInitiatedWriteOrSend, isFalse);
      expect(
        group.requiredScopes,
        isNot(contains(google_gmail.GmailApi.gmailSendScope)),
      );
      expect(
        group.requiredScopes,
        isNot(contains(google_gmail.GmailApi.gmailComposeScope)),
      );
      expect(
        group.requiredScopes,
        isNot(contains(google_gmail.GmailApi.gmailModifyScope)),
      );
      expect(
        group.requiredScopes,
        isNot(contains(google_gmail.GmailApi.mailGoogleComScope)),
      );
    });

    test('read operations cover every non-write operation', () {
      expect(
        googleConnectorReadOperations,
        unorderedEquals(
          GoogleConnectorOperation.values.where(
            (operation) => !operation.isWriteOrSend,
          ),
        ),
      );
    });

    test('write operations per product match the registry', () {
      expect(
        googleConnectorWriteOperationsForProduct(GoogleConnectorProduct.drive),
        const [GoogleConnectorOperation.driveFileWrite],
      );
      expect(
        googleConnectorWriteOperationsForProduct(GoogleConnectorProduct.gmail),
        const [
          GoogleConnectorOperation.gmailDraftCreate,
          GoogleConnectorOperation.gmailSend,
        ],
      );
      expect(
        googleConnectorWriteOperationsForProduct(
          GoogleConnectorProduct.calendar,
        ),
        const [GoogleConnectorOperation.calendarEventsWrite],
      );
      expect(
        googleConnectorWriteOperationsForProduct(
          GoogleConnectorProduct.contacts,
        ),
        isEmpty,
      );
    });

    test('classifies per-product access from granted scopes', () {
      final readOnly = googleConnectorProductAccess(
        grantedScopes: const [
          google_gmail.GmailApi.gmailMetadataScope,
          google_gmail.GmailApi.gmailReadonlyScope,
        ],
        product: GoogleConnectorProduct.gmail,
      );
      expect(readOnly.readGranted, isTrue);
      expect(readOnly.writeGranted, isFalse);
      expect(readOnly.writeSupported, isTrue);

      final partialRead = googleConnectorProductAccess(
        grantedScopes: const [google_gmail.GmailApi.gmailMetadataScope],
        product: GoogleConnectorProduct.gmail,
      );
      expect(
        partialRead.readGranted,
        isFalse,
        reason: 'content read missing means the read class is incomplete',
      );

      final readWrite = googleConnectorProductAccess(
        grantedScopes: const [
          google_gmail.GmailApi.gmailMetadataScope,
          google_gmail.GmailApi.gmailReadonlyScope,
          google_gmail.GmailApi.gmailComposeScope,
          google_gmail.GmailApi.gmailSendScope,
        ],
        product: GoogleConnectorProduct.gmail,
      );
      expect(readWrite.readGranted, isTrue);
      expect(readWrite.writeGranted, isTrue);

      final partialWrite = googleConnectorProductAccess(
        grantedScopes: const [
          google_gmail.GmailApi.gmailMetadataScope,
          google_gmail.GmailApi.gmailReadonlyScope,
          google_gmail.GmailApi.gmailComposeScope,
        ],
        product: GoogleConnectorProduct.gmail,
      );
      expect(
        partialWrite.writeGranted,
        isFalse,
        reason: 'the gmail write grant is compose plus send as one step',
      );

      final contacts = googleConnectorProductAccess(
        grantedScopes: const [
          google_people.PeopleServiceApi.contactsReadonlyScope,
        ],
        product: GoogleConnectorProduct.contacts,
      );
      expect(contacts.readGranted, isTrue);
      expect(contacts.writeGranted, isFalse);
      expect(contacts.writeSupported, isFalse);
    });

    test('normalizes and deduplicates granted scope input', () {
      expect(
        normalizeGoogleConnectorScopes(const [
          ' ${google_drive.DriveApi.driveMetadataReadonlyScope} ',
          '${google_drive.DriveApi.driveReadonlyScope} '
              '${google_gmail.GmailApi.gmailReadonlyScope}',
          google_drive.DriveApi.driveReadonlyScope,
          '',
        ]),
        const [
          google_drive.DriveApi.driveMetadataReadonlyScope,
          google_drive.DriveApi.driveReadonlyScope,
          google_gmail.GmailApi.gmailReadonlyScope,
        ],
      );
    });
  });
}

// SPDX-License-Identifier: MIT
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;

enum GoogleConnectorProduct {
  drive,
  gmail,
  calendar,
  contacts;

  String get storageValue {
    return switch (this) {
      GoogleConnectorProduct.drive => 'drive',
      GoogleConnectorProduct.gmail => 'gmail',
      GoogleConnectorProduct.calendar => 'calendar',
      GoogleConnectorProduct.contacts => 'contacts',
    };
  }
}

enum GoogleConnectorOperation {
  driveMetadataList,
  driveContentRead,
  driveFileWrite,
  gmailMetadataList,
  gmailContentRead,
  gmailDraftCreate,
  gmailSend,
  calendarEventsRead,
  calendarListRead,
  calendarEventsWrite,
  contactsRead;

  GoogleConnectorProduct get product =>
      googleConnectorScopeGroupForOperation(this).product;

  List<String> get requiredScopes =>
      googleConnectorScopeGroupForOperation(this).requiredScopes;

  bool get isWriteOrSend =>
      googleConnectorScopeGroupForOperation(this).isWriteOrSend;

  bool get requiresUserInitiatedWriteOrSend =>
      googleConnectorScopeGroupForOperation(
        this,
      ).requiresUserInitiatedWriteOrSend;

  String get storageValue {
    return switch (this) {
      GoogleConnectorOperation.driveMetadataList => 'drive_metadata_list',
      GoogleConnectorOperation.driveContentRead => 'drive_content_read',
      GoogleConnectorOperation.driveFileWrite => 'drive_file_write',
      GoogleConnectorOperation.gmailMetadataList => 'gmail_metadata_list',
      GoogleConnectorOperation.gmailContentRead => 'gmail_content_read',
      GoogleConnectorOperation.gmailDraftCreate => 'gmail_draft_create',
      GoogleConnectorOperation.gmailSend => 'gmail_send',
      GoogleConnectorOperation.calendarEventsRead => 'calendar_events_read',
      GoogleConnectorOperation.calendarListRead => 'calendar_list_read',
      GoogleConnectorOperation.calendarEventsWrite => 'calendar_events_write',
      GoogleConnectorOperation.contactsRead => 'contacts_read',
    };
  }
}

class GoogleConnectorScopeGroup {
  const GoogleConnectorScopeGroup({
    required this.product,
    required this.operation,
    required this.requiredScopes,
    required this.isWriteOrSend,
    required this.requiresUserInitiatedWriteOrSend,
  });

  final GoogleConnectorProduct product;
  final GoogleConnectorOperation operation;
  final List<String> requiredScopes;
  final bool isWriteOrSend;
  final bool requiresUserInitiatedWriteOrSend;
}

class GoogleConnectorScopeCheckResult {
  GoogleConnectorScopeCheckResult._({
    required Iterable<String> requiredScopes,
    required Iterable<String> missingScopes,
  }) : requiredScopes = List.unmodifiable(requiredScopes),
       missingScopes = List.unmodifiable(missingScopes);

  final List<String> requiredScopes;
  final List<String> missingScopes;

  bool get hasRequiredScopes => missingScopes.isEmpty;
}

const googleConnectorScopeRegistry = <GoogleConnectorScopeGroup>[
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.drive,
    operation: GoogleConnectorOperation.driveMetadataList,
    requiredScopes: [google_drive.DriveApi.driveMetadataReadonlyScope],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.drive,
    operation: GoogleConnectorOperation.driveContentRead,
    requiredScopes: [google_drive.DriveApi.driveReadonlyScope],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.drive,
    operation: GoogleConnectorOperation.driveFileWrite,
    requiredScopes: [google_drive.DriveApi.driveFileScope],
    isWriteOrSend: true,
    requiresUserInitiatedWriteOrSend: true,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.gmail,
    operation: GoogleConnectorOperation.gmailMetadataList,
    requiredScopes: [google_gmail.GmailApi.gmailMetadataScope],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.gmail,
    operation: GoogleConnectorOperation.gmailContentRead,
    requiredScopes: [google_gmail.GmailApi.gmailReadonlyScope],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.gmail,
    operation: GoogleConnectorOperation.gmailDraftCreate,
    requiredScopes: [google_gmail.GmailApi.gmailComposeScope],
    isWriteOrSend: true,
    requiresUserInitiatedWriteOrSend: true,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.gmail,
    operation: GoogleConnectorOperation.gmailSend,
    requiredScopes: [google_gmail.GmailApi.gmailSendScope],
    isWriteOrSend: true,
    requiresUserInitiatedWriteOrSend: true,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.calendar,
    operation: GoogleConnectorOperation.calendarEventsRead,
    requiredScopes: [google_calendar.CalendarApi.calendarEventsReadonlyScope],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.calendar,
    operation: GoogleConnectorOperation.calendarListRead,
    requiredScopes: [
      google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
    ],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.calendar,
    operation: GoogleConnectorOperation.calendarEventsWrite,
    requiredScopes: [google_calendar.CalendarApi.calendarEventsScope],
    isWriteOrSend: true,
    requiresUserInitiatedWriteOrSend: true,
  ),
  GoogleConnectorScopeGroup(
    product: GoogleConnectorProduct.contacts,
    operation: GoogleConnectorOperation.contactsRead,
    requiredScopes: [google_people.PeopleServiceApi.contactsReadonlyScope],
    isWriteOrSend: false,
    requiresUserInitiatedWriteOrSend: false,
  ),
];

/// Per-product agent access derived from stored granted scopes.
///
/// `readGranted` requires every read-class operation of the product to be
/// satisfied because the settings Connect flow grants the full read class in
/// one step; partially granted read scopes therefore read as not granted.
class GoogleConnectorProductAccess {
  const GoogleConnectorProductAccess({
    required this.readGranted,
    required this.writeGranted,
    required this.writeSupported,
  });

  final bool readGranted;
  final bool writeGranted;
  final bool writeSupported;
}

final _scopeGroupsByOperation =
    <GoogleConnectorOperation, GoogleConnectorScopeGroup>{
      for (final group in googleConnectorScopeRegistry) group.operation: group,
    };

final _scopeSeparator = RegExp(r'\s+');

GoogleConnectorScopeGroup googleConnectorScopeGroupForOperation(
  GoogleConnectorOperation operation,
) {
  return _scopeGroupsByOperation[operation]!;
}

List<String> requiredGoogleConnectorScopesForOperation(
  GoogleConnectorOperation operation,
) {
  return operation.requiredScopes;
}

List<String> requiredGoogleConnectorScopesForOperations(
  Iterable<GoogleConnectorOperation> operations,
) {
  final requiredScopes = <String>[];
  final seenScopes = <String>{};
  for (final operation in operations) {
    for (final scope in operation.requiredScopes) {
      if (seenScopes.add(scope)) {
        requiredScopes.add(scope);
      }
    }
  }
  return List.unmodifiable(requiredScopes);
}

GoogleConnectorScopeCheckResult checkRequiredGoogleConnectorScopes({
  required Iterable<String> grantedScopes,
  required Iterable<GoogleConnectorOperation> operations,
}) {
  final requiredScopes = requiredGoogleConnectorScopesForOperations(operations);
  final grantedScopeSet = normalizeGoogleConnectorScopes(grantedScopes).toSet();
  final missingScopes = requiredScopes.where(
    (scope) => !grantedScopeSet.contains(scope),
  );
  return GoogleConnectorScopeCheckResult._(
    requiredScopes: requiredScopes,
    missingScopes: missingScopes,
  );
}

bool hasRequiredGoogleConnectorScopes({
  required Iterable<String> grantedScopes,
  required GoogleConnectorOperation operation,
}) {
  return checkRequiredGoogleConnectorScopes(
    grantedScopes: grantedScopes,
    operations: [operation],
  ).hasRequiredScopes;
}

bool hasRequiredGoogleConnectorScopesForOperations({
  required Iterable<String> grantedScopes,
  required Iterable<GoogleConnectorOperation> operations,
}) {
  return checkRequiredGoogleConnectorScopes(
    grantedScopes: grantedScopes,
    operations: operations,
  ).hasRequiredScopes;
}

/// The read-class operations requested by the settings Connect flow.
List<GoogleConnectorOperation> get googleConnectorReadOperations =>
    List.unmodifiable(
      googleConnectorScopeRegistry
          .where((group) => !group.isWriteOrSend)
          .map((group) => group.operation),
    );

/// The write/send operations a per-product opt-in grants as one step.
/// Empty for products without write support (contacts).
List<GoogleConnectorOperation> googleConnectorWriteOperationsForProduct(
  GoogleConnectorProduct product,
) {
  return List.unmodifiable(
    googleConnectorScopeRegistry
        .where((group) => group.product == product && group.isWriteOrSend)
        .map((group) => group.operation),
  );
}

GoogleConnectorProductAccess googleConnectorProductAccess({
  required Iterable<String> grantedScopes,
  required GoogleConnectorProduct product,
}) {
  final readOperations = googleConnectorReadOperations.where(
    (operation) => operation.product == product,
  );
  final writeOperations = googleConnectorWriteOperationsForProduct(product);
  return GoogleConnectorProductAccess(
    readGranted: hasRequiredGoogleConnectorScopesForOperations(
      grantedScopes: grantedScopes,
      operations: readOperations,
    ),
    writeGranted:
        writeOperations.isNotEmpty &&
        hasRequiredGoogleConnectorScopesForOperations(
          grantedScopes: grantedScopes,
          operations: writeOperations,
        ),
    writeSupported: writeOperations.isNotEmpty,
  );
}

List<String> normalizeGoogleConnectorScopes(Iterable<String> scopes) {
  final normalizedScopes = <String>[];
  final seenScopes = <String>{};
  for (final rawScope in scopes) {
    for (final candidate in rawScope.split(_scopeSeparator)) {
      final scope = candidate.trim();
      if (scope.isEmpty) continue;
      if (seenScopes.add(scope)) {
        normalizedScopes.add(scope);
      }
    }
  }
  return List.unmodifiable(normalizedScopes);
}

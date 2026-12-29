// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

class GoogleConnectorConsentCopy {
  const GoogleConnectorConsentCopy({required this.title, required this.body});

  final String title;
  final String body;
}

GoogleConnectorConsentCopy googleConnectorConsentCopy(
  AppLocalizations l10n,
  GoogleConnectorOperation operation,
) {
  final product = _productLabel(l10n, operation.product);
  final operationLabel = _operationLabel(l10n, operation);
  if (operation.requiresUserInitiatedWriteOrSend) {
    return GoogleConnectorConsentCopy(
      title: l10n.googleConnectorConsentWriteTitle(product),
      body: l10n.googleConnectorConsentWriteBody(operationLabel),
    );
  }
  return GoogleConnectorConsentCopy(
    title: l10n.googleConnectorConsentReadTitle(product),
    body: l10n.googleConnectorConsentReadBody(operationLabel),
  );
}

String _productLabel(AppLocalizations l10n, GoogleConnectorProduct product) {
  return switch (product) {
    GoogleConnectorProduct.drive => l10n.googleConnectorProductDrive,
    GoogleConnectorProduct.gmail => l10n.googleConnectorProductGmail,
    GoogleConnectorProduct.calendar => l10n.googleConnectorProductCalendar,
    GoogleConnectorProduct.contacts => l10n.googleConnectorProductContacts,
  };
}

String _operationLabel(
  AppLocalizations l10n,
  GoogleConnectorOperation operation,
) {
  return switch (operation) {
    GoogleConnectorOperation.driveMetadataList =>
      l10n.googleConnectorOperationDriveMetadataList,
    GoogleConnectorOperation.driveContentRead =>
      l10n.googleConnectorOperationDriveContentRead,
    GoogleConnectorOperation.driveFileWrite =>
      l10n.googleConnectorOperationDriveFileWrite,
    GoogleConnectorOperation.gmailMetadataList =>
      l10n.googleConnectorOperationGmailMetadataList,
    GoogleConnectorOperation.gmailContentRead =>
      l10n.googleConnectorOperationGmailContentRead,
    GoogleConnectorOperation.gmailDraftCreate =>
      l10n.googleConnectorOperationGmailDraftCreate,
    GoogleConnectorOperation.gmailSend =>
      l10n.googleConnectorOperationGmailSend,
    GoogleConnectorOperation.calendarEventsRead =>
      l10n.googleConnectorOperationCalendarEventsRead,
    GoogleConnectorOperation.calendarListRead =>
      l10n.googleConnectorOperationCalendarListRead,
    GoogleConnectorOperation.calendarEventsWrite =>
      l10n.googleConnectorOperationCalendarEventsWrite,
    GoogleConnectorOperation.contactsRead =>
      l10n.googleConnectorOperationContactsRead,
  };
}

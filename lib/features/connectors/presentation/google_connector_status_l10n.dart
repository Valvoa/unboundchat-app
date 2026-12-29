// SPDX-License-Identifier: MIT
import 'package:unboundchat/l10n/app_localizations.dart';

import '../domain/google_connector_scope_registry.dart';
import 'google_connector_settings_controller.dart';

String googleConnectorStatusLabel(
  AppLocalizations l10n,
  GoogleConnectorSettingsStatus status,
) {
  return switch (status) {
    GoogleConnectorSettingsStatus.disconnected => l10n.notConnected,
    GoogleConnectorSettingsStatus.connected => l10n.connected,
    GoogleConnectorSettingsStatus.reconnectRequired =>
      l10n.googleConnectorReconnectRequired,
    GoogleConnectorSettingsStatus.error => l10n.googleConnectorErrorStatus,
    GoogleConnectorSettingsStatus.disconnecting =>
      l10n.googleConnectorActionInProgress,
  };
}

String googleConnectorProductLabel(
  AppLocalizations l10n,
  GoogleConnectorProduct product,
) {
  return switch (product) {
    GoogleConnectorProduct.drive => l10n.googleConnectorProductDrive,
    GoogleConnectorProduct.gmail => l10n.googleConnectorProductGmail,
    GoogleConnectorProduct.calendar => l10n.googleConnectorProductCalendar,
    GoogleConnectorProduct.contacts => l10n.googleConnectorProductContacts,
  };
}

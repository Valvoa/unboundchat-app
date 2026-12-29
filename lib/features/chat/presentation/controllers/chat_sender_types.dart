// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

/// Classification of an outbound snackbar from ChatSender.
///
/// ChatSender does not depend on a BuildContext or theme; the screen maps this
/// semantic kind to presentation details.
enum SnackBarKind { neutral, error, warning, info }

/// Callback shape for surfacing a snackbar from ChatSender to the owning screen.
typedef ShowSnackBar =
    void Function({
      required String message,
      SnackBarKind kind,
      String? actionLabel,
      VoidCallback? onAction,
    });

({bool webSearch, bool zdr}) entitlementMaskedSendToggles({
  required bool webSearchUnlocked,
  required bool zdrUnlocked,
  required bool webSearchEnabled,
  required bool zdrEnabled,
}) {
  return (
    webSearch: webSearchUnlocked && webSearchEnabled,
    zdr: zdrUnlocked && zdrEnabled,
  );
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/page_transitions.dart';
import '../screens/auth_method_screen.dart';

/// Utility class for showing the sync authentication flow.
///
/// Use [SyncAuthDialog.show(context)] to show the full-screen auth flow.
/// This navigates to [AuthMethodScreen] which handles all auth methods
/// (email, Google, anonymous).
class SyncAuthDialog {
  SyncAuthDialog._(); // Private constructor to prevent instantiation

  /// Shows the full-screen auth method selection.
  /// Returns true if authentication was successful, false/null otherwise.
  static Future<bool?> show(BuildContext context) {
    return Navigator.of(context).push<bool>(
      platformPageRoute(builder: (context) => const AuthMethodScreen()),
    );
  }
}

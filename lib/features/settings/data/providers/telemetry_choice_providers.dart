// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_service_providers.dart' as settings;

/// Feature-local access points for the optional reporting choice dialog.
///
/// These are the same provider objects as in `settings_service_providers.dart`,
/// so its overrides stay effective, without that file's service re-exports.
final analyticsServiceProvider = settings.analyticsServiceProvider;
final analyticsEnabledProvider = settings.analyticsEnabledProvider;
final sentryServiceProvider = settings.sentryServiceProvider;

/// The newest reporting choice made in Settings or the first-run dialog, the
/// late notice it showed, and whether a dialog save may still win.
///
/// Only a user's tap advances it, unlike the service's own epoch, which an
/// internal rollback advances too.
class TelemetryChoiceOwner extends ChangeNotifier {
  int _latest = 0;
  int _saving = 0;
  VoidCallback? _dismissNotice;

  /// Whether a dialog save is still running: its answer may still arrive.
  bool get saving => _saving > 0;

  /// Makes a new choice the newest and retires the previous choice's notice.
  int claim() {
    _dismissNotice?.call();
    _dismissNotice = null;
    return ++_latest;
  }

  bool isCurrent(int choice) => choice == _latest;

  /// Keeps [dismiss] as the notice of [choice] while it is the newest.
  void ownNotice(int choice, VoidCallback dismiss) {
    if (isCurrent(choice)) _dismissNotice = dismiss;
  }

  void beginSave() {
    _saving++;
    notifyListeners();
  }

  void endSave() {
    _saving--;
    notifyListeners();
  }
}

final telemetryChoiceOwnerProvider = Provider<TelemetryChoiceOwner>((ref) {
  final owner = TelemetryChoiceOwner();
  ref.onDispose(owner.dispose);
  return owner;
});

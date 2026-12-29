// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

import 'app_config.dart';

/// Single switch for every paid-feature reminder in the app.
///
/// FOSS includes local tools without a paid client tier.
/// Apple App Store builds sell no subscription (guideline 3.1.1), so every
/// subscription / Pro / upgrade / trial / paywall reminder is *hidden*, never
/// removed: the widgets, routes and ARB keys all stay. The day subscriptions
/// exist on Apple, [AppConfig.kSubscriptionsEnabled] flips and every surface
/// comes back with no further code change.
///
/// Lives in `core/config` (next to [AppConfig]) because chat, app-shell,
/// support and settings surfaces all consult it; a presentation-layer home
/// would force the other layers to import a Settings widget file.
class PaywallCopy {
  PaywallCopy._();

  /// Test seam: [AppConfig.kSubscriptionsEnabled] is derived from the host
  /// platform and the build profile, so tests cannot produce the future
  /// "Apple build that does sell subscriptions" configuration without it.
  /// Reset to `null` in `tearDown`. Never set in production code.
  @visibleForTesting
  static bool? debugShowPaidFeatureRemindersOverride;

  /// Whether the app may show subscription, Pro, upgrade, trial, paywall or
  /// pricing copy at all.
  static bool get showPaidFeatureReminders =>
      !AppConfig.kIsFoss &&
      (debugShowPaidFeatureRemindersOverride ??
          AppConfig.kSubscriptionsEnabled);
}

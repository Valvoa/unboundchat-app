// SPDX-License-Identifier: MIT
import '../../l10n/app_localizations.dart';
import '../../services/subscription/premium_features.dart';

/// Translated names for the features an upgrade surface advertises.
extension PremiumFeatureL10n on PremiumFeature {
  /// The feature name in the language of [l10n].
  ///
  /// Only paid features are named on the banner, the plan table and the
  /// subscription-ended dialog, so only they have translations; a free
  /// feature keeps its English [PremiumFeature.displayName].
  String localizedName(AppLocalizations l10n) => switch (this) {
    PremiumFeature.cloudSync => l10n.premiumFeatureCloudSync,
    PremiumFeature.serverAlerts => l10n.serverAlertSettingTitle,
    _ => displayName,
  };
}

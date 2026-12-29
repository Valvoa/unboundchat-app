// SPDX-License-Identifier: MIT
import '../../../../l10n/app_localizations.dart';
import '../../../hermes/hermes_native_control.dart';

/// Shared menu/dialog wording; command descriptions still come from the catalog.
String hermesNativeControlLabel(
  AppLocalizations l10n,
  HermesNativeControl control,
) => switch (control) {
  HermesNativeControl.rename => l10n.rename,
  HermesNativeControl.branchHere => l10n.hermesControlBranchHere,
  HermesNativeControl.rollbackList => l10n.hermesControlCheckpoints,
  HermesNativeControl.rollbackTo => l10n.hermesControlRollback,
  HermesNativeControl.modelOverride => l10n.hermesControlModel,
  HermesNativeControl.stop => l10n.stop,
  HermesNativeControl.newConversation => l10n.newChat,
};

/// Admission labels deliberately never describe stock command execution.
String hermesNativeControlStateLabel(
  AppLocalizations l10n,
  HermesNativeControlSubmissionState state, {
  String agentName = 'Hermes',
}) => switch (state) {
  HermesNativeControlSubmissionState.submitted => l10n.agentControlSubmitted(
    agentName,
  ),
  HermesNativeControlSubmissionState.requested => l10n.hermesStopRequested,
  HermesNativeControlSubmissionState.unconfirmed =>
    l10n.hermesControlUnconfirmed,
  HermesNativeControlSubmissionState.failed => l10n.hermesControlFailed,
};

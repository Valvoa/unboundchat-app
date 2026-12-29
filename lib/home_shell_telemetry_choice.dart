// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/config/backend_build_profile.dart';
import 'core/local_data/local_data_identity.dart';
import 'core/local_data/local_data_partition_controller.dart';
import 'core/navigation/notification_route_admission.dart';
import 'features/onboarding/presentation/screens/onboarding_screen.dart';
import 'features/settings/data/providers/password_recovery_provider.dart';
import 'features/settings/data/providers/telemetry_choice_providers.dart';
import 'features/settings/presentation/widgets/telemetry_choice_dialog.dart';
import 'l10n/app_localizations.dart';
import 'services/analytics/analytics_service.dart' show TelemetryChoiceState;
import 'services/security/app_lock_service.dart';
import 'shared/widgets/app_feedback.dart';

/// Set once the user dismissed the reporting question: it is not asked again
/// in this process. Nothing is stored, so the next cold start asks again.
final telemetryChoiceDismissedProvider =
    NotifierProvider<TelemetryChoiceDismissed, bool>(
      TelemetryChoiceDismissed.new,
    );

class TelemetryChoiceDismissed extends Notifier<bool> {
  @override
  bool build() => false;

  void dismiss() => state = true;
}

/// Asks about optional reports on the first usable screen, onboarding or the
/// completed Home shell, and shows a late failure of the answer there.
///
/// It sits above both screens, so the run's state survives completing
/// onboarding. Every input change checks again; there are no timers.
class TelemetryChoiceHost extends ConsumerStatefulWidget {
  const TelemetryChoiceHost({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<TelemetryChoiceHost> createState() =>
      _TelemetryChoiceHostState();
}

class _TelemetryChoiceHostState extends ConsumerState<TelemetryChoiceHost>
    with WidgetsBindingObserver {
  late final NotificationRouteAdmission _notifications;
  late final ValueNotifier<bool> _languageStep;
  late final TelemetryChoiceOwner _owner;

  /// The dialog route this host opened, until it is gone.
  Route<dynamic>? _route;
  bool _hostClosed = false;
  ({TelemetryChoiceAnswer answer, LocalDataIdentity identity})? _late;
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _notifications = ref.read(notificationRouteAdmissionProvider)
      ..addListener(_schedule);
    _languageStep = ref.read(onboardingLanguageStepProvider)
      ..addListener(_schedule);
    _owner = ref.read(telemetryChoiceOwnerProvider)..addListener(_schedule);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _notifications.removeListener(_schedule);
    _languageStep.removeListener(_schedule);
    _owner.removeListener(_schedule);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _schedule();

  /// Listeners can fire while descendants build, so the check runs after it.
  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        _scheduled = false;
        if (mounted) _check();
      })
      ..ensureVisualUpdate();
  }

  void _check() {
    final recovery = ref.read(passwordRecoveryVisibleProvider);
    if (_route case final route?) {
      // Recovery is never covered: remove exactly this route, undecided.
      if (recovery && route.isActive) {
        _hostClosed = true;
        route.navigator!.removeRoute(route);
      }
      return;
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final partition = ref.read(localDataPartitionControllerProvider);
    final safe =
        !recovery &&
        ref.read(isAppLockResolvedProvider) &&
        !ref.read(isAppLockedProvider) &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready &&
        partition.isReady &&
        (lifecycle == null || lifecycle == AppLifecycleState.resumed);
    // Neither the question nor a late notice shows under another route.
    if (!safe || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
    _presentLateFailure();
    final completed = ref.read(onboardingCompletedProvider).asData?.value;
    // Onboarding waits for a language; the shell for notification routing.
    final screenReady = switch (completed) {
      false => !_languageStep.value,
      true => !_notifications.pending,
      null => false,
    };
    // Without a backend there is nothing to ask consent for.
    if (screenReady &&
        BackendBuildProfile.selected.isConfigured &&
        !ref.read(telemetryChoiceDismissedProvider) &&
        !_owner.saving &&
        ref.read(analyticsServiceProvider).telemetryChoice ==
            TelemetryChoiceState.unanswered) {
      _open();
    }
  }

  void _open() {
    var answered = false;
    _hostClosed = false;
    Route<dynamic>? opened;
    unawaited(
      showTelemetryChoiceDialog(
        context,
        onRouteCreated: (route) => _route = opened = route,
        onAnswered: (answer) {
          answered = true;
          _observe(answer);
        },
      ).then((_) async {
        // The pop only starts the closing transition: wait until it is gone.
        if (opened case final TransitionRoute<dynamic> route) {
          await route.completed;
        }
        if (!mounted) return;
        _route = null;
        // A host close is no dismissal: it asks again once admitted.
        if (!answered && !_hostClosed) {
          ref.read(telemetryChoiceDismissedProvider.notifier).dismiss();
        }
        _schedule();
      }),
    );
  }

  /// The dialog already logged a failure; this host only shows it.
  void _observe(TelemetryChoiceAnswer answer) {
    if (!mounted) return;
    final identity = ref.read(localDataIdentityProvider);
    unawaited(
      answer.effect.then((failure) {
        if (failure == null || !mounted) return;
        _late = (answer: answer, identity: identity);
        _schedule();
      }),
    );
  }

  void _presentLateFailure() {
    final late = _late;
    if (late == null) return;
    _late = null;
    final (:answer, :identity) = late;
    final enabled = ref.read(analyticsServiceProvider).isEnabled;
    // A newer choice, another partition or a yes since a refusal took over.
    if (!_owner.isCurrent(answer.choice) ||
        ref.read(localDataIdentityProvider) != identity ||
        (!answer.granted && enabled)) {
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    _owner.ownNotice(
      answer.choice,
      AppFeedback.ownedError(
        context,
        answer.granted && enabled
            ? l10n.helpImproveAppOnUnconfirmed
            : !answer.granted && !ref.read(sentryServiceProvider).isEnabled
            ? l10n.helpImproveAppOffIncomplete
            : l10n.failedToSave(l10n.unknownError),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Each admission input rebuilds this host, which then checks again.
    ref.watch(onboardingCompletedProvider);
    ref.watch(passwordRecoveryVisibleProvider);
    ref.watch(isAppLockResolvedProvider);
    ref.watch(isAppLockedProvider);
    ref.watch(localDataIdentityProvider);
    ref.watch(localDataPartitionAccessProvider);
    ref.watch(localDataPartitionControllerProvider);
    ModalRoute.of(context);
    _schedule();
    return widget.child;
  }
}

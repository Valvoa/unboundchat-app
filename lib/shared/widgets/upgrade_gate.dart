// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/paywall_copy.dart';
import '../../core/config/platform_ui.dart';
import '../../services/subscription/premium_features.dart';
import '../providers/pending_identity_action.dart';
import '../providers/subscription_presentation_provider.dart';
import '../utils/app_overlays.dart';
import 'upgrade_prompt_sheet.dart';

/// How many paywall sheets [UpgradeGate] has open or opening in this
/// container, so a scheduled pitch stands down instead of stacking a second
/// sheet.
final upgradeSheetPresenceProvider =
    NotifierProvider<UpgradeSheetPresenceNotifier, int>(
      UpgradeSheetPresenceNotifier.new,
    );

/// Counts each sheet from the synchronous step that pushes it until its route
/// ends. Only [UpgradeGate] writes the count: from the event or frame
/// callback that opens a sheet, and from route and post-frame callbacks.
/// Never from widget lifecycles, where Riverpod forbids provider writes.
class UpgradeSheetPresenceNotifier extends Notifier<int> {
  _SheetReservation? _scheduled;

  @override
  int build() => 0;

  /// Whether a paywall sheet is open or already pushed and opening.
  bool get isOpen => state > 0;

  _SheetReservation _reserve({required bool scheduled}) {
    final reservation = _SheetReservation(this);
    if (scheduled) _scheduled = reservation;
    state++;
    return reservation;
  }

  void _retireScheduled() {
    final route = _scheduled?._route;
    if (route != null && route.isActive) {
      route.navigator!.removeRoute(route, false);
    }
  }

  void _release(_SheetReservation reservation) {
    if (_scheduled == reservation) _scheduled = null;
    // A route or frame callback can outlive the container.
    if (ref.mounted) state--;
  }
}

/// One counted sheet, released exactly once: when its route completes or,
/// since a disposed navigator never completes its routes, at the end of the
/// first frame in which no mounted sheet holds it.
final class _SheetReservation {
  _SheetReservation(this._presence);

  UpgradeSheetPresenceNotifier? _presence;
  Route<bool>? _route;
  int _holders = 0;

  void release() {
    final presence = _presence;
    if (presence == null) return;
    _presence = null;
    _route = null;
    presence._release(this);
  }

  void releaseAfterFrameUnlessHeld() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_holders == 0) release();
    });
  }
}

/// The one paywall entry point (P116).
///
/// Every upgrade pitch in the app flows through here into the single
/// [UpgradePromptSheet]; contextual copy comes from the sheet's
/// [PremiumFeature] slot. Gating reads the shared entitlement providers
/// (effectiveProProvider composition),
/// never the raw store flag.
class UpgradeGate {
  UpgradeGate._();

  /// Last-moment feature gate: `true` when the user may use [feature] —
  /// either already unlocked, or unlocked right now through the sheet.
  ///
  /// Free features short-circuit. The sheet pops `true` on a successful
  /// purchase/trial/restore; as a belt-and-braces fallback the entitlement
  /// is re-read after the sheet closes (covers entitlement streams landing
  /// a beat after the sheet is dismissed).
  static Future<bool> check({
    required BuildContext context,
    required WidgetRef ref,
    required PremiumFeature feature,
  }) async {
    if (feature.isFree) return true;
    if (ref.read(sharedFeatureUnlockedProvider(feature))) return true;
    // Builds that sell nothing have no pitch to make: report the entitlement
    // as it stands instead of opening a paywall that cannot transact.
    if (!PaywallCopy.showPaidFeatureReminders) return false;
    if (!context.mounted) return false;

    final unlocked = await show(context, feature: feature);
    if (unlocked) return true;
    return ref.read(sharedFeatureUnlockedProvider(feature));
  }

  /// Show the paywall sheet. [feature] selects the contextual copy slot
  /// (headline highlight + subtitle); null shows the generic pitch.
  /// [resumeAction] is the staged identity action this sheet alone may claim
  /// (the root resumer hands it); a sheet without one never claims one.
  /// A scheduled reminder yields to this request.
  /// Returns `true` when the sheet closed after a successful
  /// purchase/trial/restore.
  static Future<bool> show(
    BuildContext context, {
    PremiumFeature? feature,
    String selectedPlanId = 'yearly',
    PendingIdentityAction? resumeAction,
  }) async {
    // The single paywall entry point is also the single place to close it on
    // builds that sell nothing; every call site inherits the gate.
    if (!PaywallCopy.showPaidFeatureReminders) return false;
    final presence = _presence(context);
    presence._retireScheduled();
    return _open(
      context,
      presence,
      feature: feature,
      selectedPlanId: selectedPlanId,
      resumeAction: resumeAction,
    );
  }

  /// Opens the generic paywall for a scheduled pitch (the startup nudge)
  /// only when no paywall sheet is open or opening in this container.
  ///
  /// Returns `null` when the pitch stood down and nothing was pushed;
  /// otherwise the pushed sheet's [show] result. The check, the count and
  /// the push run in one synchronous step, so no other sheet can open
  /// between them.
  static Future<bool>? showUnlessOpen(BuildContext context) {
    if (!PaywallCopy.showPaidFeatureReminders) return null;
    final presence = _presence(context);
    if (presence.isOpen) return null;
    return _open(context, presence, scheduled: true);
  }

  static UpgradeSheetPresenceNotifier _presence(BuildContext context) =>
      ProviderScope.containerOf(
        context,
        listen: false,
      ).read(upgradeSheetPresenceProvider.notifier);

  /// Reserves and pushes the sheet in one synchronous step.
  static Future<bool> _open(
    BuildContext context,
    UpgradeSheetPresenceNotifier presence, {
    bool scheduled = false,
    PremiumFeature? feature,
    String selectedPlanId = 'yearly',
    PendingIdentityAction? resumeAction,
  }) {
    final reservation = presence._reserve(scheduled: scheduled);
    final Future<bool?> closed;
    var pushed = false;
    try {
      closed = showAppSheet<bool>(
        context: context,
        showGrabHandle: false,
        isScrollControlled: true,
        builder: (_) => _UpgradeSheetPresenceScope(
          reservation: reservation,
          child: UpgradePromptSheet(
            feature: feature,
            selectedPlanId: selectedPlanId,
            resumeAction: resumeAction,
          ),
        ),
      );
      pushed = true;
    } finally {
      if (!pushed) reservation.release();
    }
    if (scheduled) {
      // Desktop dialogs use the root navigator, while mobile sheets use the
      // nearest one. Inspect the top route immediately after the push, before
      // its builder runs. Always stop the predicate without popping anything.
      final navigator = Navigator.of(
        context,
        rootNavigator: PlatformUI.isDesktop,
      );
      navigator.popUntil((route) {
        if (route is Route<bool> && identical(route.popped, closed)) {
          reservation._route = route;
        }
        return true;
      });
    }
    reservation.releaseAfterFrameUnlessHeld();
    return closed
        .whenComplete(reservation.release)
        .then((result) => result == true);
  }
}

/// Holds the sheet's reservation while the sheet is mounted. A disposed
/// sheet hands the release to a post-frame callback instead of writing the
/// count during dispose.
class _UpgradeSheetPresenceScope extends StatefulWidget {
  const _UpgradeSheetPresenceScope({
    required this.reservation,
    required this.child,
  });

  final _SheetReservation reservation;
  final Widget child;

  @override
  State<_UpgradeSheetPresenceScope> createState() =>
      _UpgradeSheetPresenceScopeState();
}

class _UpgradeSheetPresenceScopeState
    extends State<_UpgradeSheetPresenceScope> {
  late final _SheetReservation _reservation = widget.reservation;

  @override
  void initState() {
    super.initState();
    _reservation._holders++;
  }

  @override
  void dispose() {
    _reservation._holders--;
    _reservation.releaseAfterFrameUnlessHeld();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

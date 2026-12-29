// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/onboarding/presentation/screens/onboarding_screen.dart';
import '../../features/settings/data/providers/password_recovery_provider.dart';
import '../../features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../../services/security/app_lock_service.dart';
import '../../services/sync/sync_unlock_state.dart';
import '../../shared/providers/pending_backup_restore.dart';
import '../../shared/providers/pending_identity_action.dart';
import '../../shared/widgets/lock_overlay.dart';
import '../../shared/widgets/open_rail/theme_reveal.dart';
import '../config/layout_class.dart';
import '../local_data/local_data_identity.dart';
import '../local_data/local_data_partition_controller.dart';
import 'app_routes.dart';
import 'navigation_diagnostics.dart';
import 'notification_route_admission.dart';

/// Keeps the cover records used by the update flow in this provider container.
final updateFlowAdmissionProvider = Provider<UpdateFlowAdmission>((ref) {
  final admission = UpdateFlowAdmission();
  ref.onDispose(() {
    admission._routes.clear();
    admission._offerRoutes.clear();
    admission._guestImportOverlays.clear();
    admission.homeNavigation._clear();
  });
  return admission;
});

/// Tracks update dialogs and Guest import covers through their removal.
class UpdateFlowAdmission {
  final _routes = Set<TransitionRoute<dynamic>>.identity();
  final _offerRoutes =
      Map<
        TransitionRoute<dynamic>,
        ({NavigatorState navigator, bool returnOwned})
      >.identity();
  final _returnOwnedOffers = Expando<bool>();
  final _guestImportOverlays = Set<OverlayEntry>.identity();

  final homeNavigation = UpdateHomeNavigation();

  bool get hasLiveUpdateRoute => _routes.isNotEmpty;
  bool get hasGuestImportCover => _guestImportOverlays.isNotEmpty;

  /// Keeps return ownership with a publication even after its route closes.
  void markReturnOffer(Object offer) => _returnOwnedOffers[offer] = true;

  bool isReturnOwned(Object? offer) =>
      offer != null && _returnOwnedOffers[offer] == true;

  /// Whether an existing offer takes the slot for a return-owned handoff.
  bool hasBlockingOffer(BuildContext context, Object? offer) =>
      _blockingOffers(context, offer).isNotEmpty;

  /// Waits for the return offer on this navigator to release its slot.
  Future<void>? returnOfferCompletion(BuildContext context, Object? offer) =>
      _blockingOffers(context, offer)
          .where((route) => _offerRoutes[route]!.returnOwned)
          .firstOrNull
          ?.completed;

  /// A Ready reopen can wait if the slot is occupied only by retiring offers.
  Future<void>? blockingOfferRetirement(BuildContext context, Object? offer) {
    TransitionRoute<dynamic>? retiring;
    for (final route in _blockingOffers(context, offer)) {
      if (route.isActive) return null;
      retiring ??= route;
    }
    return retiring?.completed;
  }

  Iterable<TransitionRoute<dynamic>> _blockingOffers(
    BuildContext context,
    Object? offer,
  ) {
    if (_offerRoutes.isEmpty) return const [];
    final navigator = Navigator.of(context, rootNavigator: true);
    final offers = _offerRoutes.entries.where(
      (entry) => identical(entry.value.navigator, navigator),
    );
    if (!isReturnOwned(offer) &&
        !offers.any((entry) => entry.value.returnOwned)) {
      return const [];
    }
    return offers.map((entry) => entry.key);
  }

  /// Registers before push and returns the rollback for a failed push.
  VoidCallback registerUpdateRoute(
    TransitionRoute<dynamic> route, {
    (NavigatorState, Object)? offer,
  }) {
    _routes.add(route);
    if (offer != null) {
      _offerRoutes[route] = (
        navigator: offer.$1,
        returnOwned: isReturnOwned(offer.$2),
      );
    }
    void retire() {
      _routes.remove(route);
      _offerRoutes.remove(route);
    }

    unawaited(route.completed.then((_) => retire()));
    return retire;
  }

  /// Registers before insertion and returns the callback to run after removal.
  VoidCallback registerGuestImportOverlay(OverlayEntry entry) {
    _guestImportOverlays.add(entry);
    void retireWhenUnmounted() {
      if (entry.mounted) return;
      entry.removeListener(retireWhenUnmounted);
      _guestImportOverlays.remove(entry);
    }

    return () {
      if (entry.mounted) {
        entry.addListener(retireWhenUnmounted);
      } else {
        // Insertion and removal can happen before the entry ever mounts.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          retireWhenUnmounted();
        });
      }
    };
  }
}

typedef _UpdateHomeOwnership = ({
  LocalDataIdentity identity,
  int partitionRevision,
  UpdateHomeNavigationSnapshot navigation,
  int notificationRevision,
});

/// Owns the lifecycle edge and the Home proof for a single shell mount.
class UpdateHomeReturn {
  UpdateHomeReturn(
    this._ref, {
    required int Function() partitionRevision,
    required Future<VoidCallback?> Function() observeOffer,
  }) : _partitionRevision = partitionRevision,
       _observeOffer = observeOffer {
    _listener = AppLifecycleListener(onStateChange: _onLifecycleChange);
  }

  final WidgetRef _ref;
  final int Function() _partitionRevision;
  // Produces a synchronous push that verifies the exact observed publication.
  final Future<VoidCallback?> Function() _observeOffer;
  late final AppLifecycleListener _listener;
  Future<bool>? _eligibility;
  bool _eligible = false;
  bool _armed = false;
  bool _disposed = false;
  int _foregroundRevision = 0;

  /// Replaces the evidence whenever the service providing it changes.
  void prime(Future<bool>? eligibility) {
    _eligibility = eligibility;
    _eligible = false;
    _foregroundRevision++;
    if (eligibility == null) return;
    unawaited(
      eligibility.then((eligible) {
        if (!_disposed && identical(_eligibility, eligibility)) {
          _eligible = eligible;
        }
      }),
    );
  }

  void dispose() {
    _disposed = true;
    _listener.dispose();
  }

  /// Checks the current painted Home host after an update route retires.
  bool canPresentOnHome() =>
      _captureHome() != null &&
      LockOverlay.captureStrictInputAdmission(_ref.context) != null;

  void _onLifecycleChange(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.detached:
        _armed = false;
        _foregroundRevision++;
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _armed = true;
        _foregroundRevision++;
      case AppLifecycleState.inactive:
        _foregroundRevision++;
      case AppLifecycleState.resumed:
        final admittedEdge = _armed;
        _armed = false;
        if (admittedEdge) unawaited(_checkOnReturn());
    }
  }

  Future<void> _checkOnReturn() async {
    final ownership = _captureHome();
    if (ownership == null) return;
    final lock = LockOverlay.captureStrictInputAdmission(_ref.context);
    if (lock == null) return;
    final foregroundRevision = _foregroundRevision;
    final present = await _observeOffer();
    if (present == null ||
        foregroundRevision != _foregroundRevision ||
        _captureHome() != ownership ||
        !lock()) {
      return;
    }
    present();
  }

  _UpdateHomeOwnership? _captureHome() {
    if (_disposed || !_eligible || !_ref.context.mounted) return null;
    final context = _ref.context;
    final onboarding = _ref.read(onboardingCompletedProvider);
    final identity = _ref.read(localDataIdentityProvider);
    final partition = _ref.read(localDataPartitionControllerProvider);
    final notification = _ref.read(notificationRouteAdmissionProvider);
    final sync = _ref.read(syncUnlockStateProvider).status;
    final admission = _ref.read(updateFlowAdmissionProvider);
    if (AppLayoutClass.of(context) != AppLayoutClass.phone ||
        onboarding.isLoading ||
        onboarding.asData?.value != true ||
        _ref.read(passwordRecoveryVisibleProvider) ||
        _ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready ||
        !partition.isReady ||
        partition.activeIdentity != identity ||
        notification.pending ||
        _ref.read(pendingBackupRestoreProvider) != null ||
        _ref.read(pendingIdentityActionProvider) != null ||
        _ref.read(resumingIdentityActionProvider) != null ||
        (sync != SyncUnlockStatus.ready &&
            sync != SyncUnlockStatus.notApplicable) ||
        !_ref.read(syncUnlockPromptCoordinatorProvider).canOpen ||
        !_ref.read(isAppLockResolvedProvider) ||
        _ref.read(isAppLockedProvider) ||
        admission.hasLiveUpdateRoute ||
        admission.hasGuestImportCover ||
        !ThemeRevealHost.isUncovered(context)) {
      return null;
    }
    final location = GoRouter.maybeOf(
      context,
    )?.routerDelegate.currentConfiguration.uri;
    if (location == null) return null;
    final navigation = admission.homeNavigation.capturePhoneHome(location);
    if (navigation == null) return null;
    return (
      identity: identity,
      partitionRevision: _partitionRevision(),
      navigation: navigation,
      notificationRevision: notification.revision,
    );
  }
}

/// The navigators that must each own their expected route for bare phone Home.
enum UpdateHomeNavigator { root, startup, workspace }

/// Identity and navigation revision of one painted route witness.
typedef UpdateHomeRouteSnapshot = ({
  ModalRoute<dynamic> route,
  int revision,
  Object mount,
});

/// Compare with a fresh capture to confirm the same Home still owns navigation.
typedef UpdateHomeNavigationSnapshot = ({
  UpdateHomeRouteSnapshot root,
  UpdateHomeRouteSnapshot startup,
  UpdateHomeRouteSnapshot workspace,
});

/// Synchronous admission evidence from the real, mounted router children.
class UpdateHomeNavigation {
  static final _homeLocation = Uri(path: HomeRoute.path);
  final _witnesses = {
    for (final navigator in UpdateHomeNavigator.values)
      navigator: <_RenderUpdateHomeWitness>{},
  };

  Widget witness(
    UpdateHomeNavigator navigator,
    DiagnosticNavigationObserver observer,
    Widget child,
  ) => _UpdateHomeWitness(
    key: ObjectKey(observer),
    mounts: _witnesses[navigator]!,
    observer: observer,
    child: child,
  );

  /// [location] is the current router configuration, read at admission.
  UpdateHomeNavigationSnapshot? capturePhoneHome(Uri location) {
    if (location != _homeLocation) return null;
    final root = _capture(UpdateHomeNavigator.root);
    final startup = _capture(UpdateHomeNavigator.startup);
    final workspace = _capture(UpdateHomeNavigator.workspace);
    if (root == null || startup == null || workspace == null) return null;
    return (root: root, startup: startup, workspace: workspace);
  }

  UpdateHomeRouteSnapshot? _capture(UpdateHomeNavigator navigator) =>
      _witnesses[navigator]!.singleOrNull?.capture();

  void _clear() {
    for (final mounts in _witnesses.values) {
      mounts.clear();
    }
  }
}

class _UpdateHomeWitness extends SingleChildRenderObjectWidget {
  const _UpdateHomeWitness({
    required super.key,
    required this.mounts,
    required this.observer,
    required super.child,
  });

  final Set<_RenderUpdateHomeWitness> mounts;
  final DiagnosticNavigationObserver observer;

  @override
  _RenderUpdateHomeWitness createRenderObject(BuildContext context) =>
      _RenderUpdateHomeWitness(mounts, observer)..updateRoute(
        ModalRoute.of(context),
        TickerMode.valuesOf(context).enabled,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderUpdateHomeWitness renderObject,
  ) {
    renderObject.updateRoute(
      ModalRoute.of(context),
      TickerMode.valuesOf(context).enabled,
    );
  }
}

class _RenderUpdateHomeWitness extends RenderProxyBox {
  _RenderUpdateHomeWitness(this._mounts, this._observer);

  final Set<_RenderUpdateHomeWitness> _mounts;
  final DiagnosticNavigationObserver _observer;
  late Object _mount;
  ModalRoute<dynamic>? _route;
  bool _tickerEnabled = false;
  int? _paintedRevision;

  void updateRoute(ModalRoute<dynamic>? route, bool tickerEnabled) {
    if (identical(_route, route) && _tickerEnabled == tickerEnabled) return;
    _route = route;
    _tickerEnabled = tickerEnabled;
    _paintedRevision = null;
    // A revealed overlay entry can reuse its cached page layer. Paint the
    // witness in that frame to prove the route after an opaque cover retires.
    markNeedsPaint();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _mount = Object();
    _mounts.add(this);
  }

  @override
  void detach() {
    _mounts.remove(this);
    _paintedRevision = null;
    super.detach();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (_tickerEnabled && !size.isEmpty) _paintedRevision = _observer.revision;
  }

  UpdateHomeRouteSnapshot? capture() {
    final route = _route;
    if (route == null ||
        !_observer.isUncovered(route, paintedRevision: _paintedRevision)) {
      return null;
    }
    return (route: route, revision: _observer.revision, mount: _mount);
  }
}

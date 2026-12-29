// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/chat/presentation/providers/chat_providers.dart';
import '../../features/settings/data/providers/password_recovery_provider.dart';
import '../../services/logging/log_events.dart';
import '../../services/security/app_lock_service.dart';
import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../config/platform_ui.dart';
import '../local_data/local_data_identity.dart';
import '../local_data/local_data_partition_controller.dart';
import 'app_routes.dart';
import 'notification_route_admission.dart';
import '../../services/background/background_streaming_service.dart';
import 'chat_route_record.dart';

/// Restores only a validated Android background-system-kill destination.
class ChatRouteRestoration extends ConsumerStatefulWidget {
  const ChatRouteRestoration({
    super.key,
    required this.location,
    required this.child,
  });

  /// Only used in memory; URLs and their query parameters are never saved.
  final Uri location;
  final Widget child;

  @override
  ConsumerState<ChatRouteRestoration> createState() =>
      _ChatRouteRestorationState();
}

class _ChatRouteRestorationState extends ConsumerState<ChatRouteRestoration>
    with WidgetsBindingObserver {
  GoRouter? _router;
  late BackgroundChatStore _store;
  BackgroundChatRecord? _candidate;
  bool _loading = true;
  bool _checking = false;
  int _generation = 0;
  int _storeRevision = 0;
  late NotificationRouteAdmission _notifications;
  late int _notificationRevision;

  @override
  void initState() {
    super.initState();
    _notifications = ref.read(notificationRouteAdmissionProvider);
    _notificationRevision = _notifications.revision;
    _notifications.addListener(_notificationChanged);
    _store = ref.read(backgroundChatStoreProvider);
    _storeRevision = _store.revision;
    WidgetsBinding.instance.addObserver(this);
    if (PlatformUI.isMobile) {
      unawaited(_load());
    } else {
      _loading = false;
    }
  }

  void _notificationChanged() {
    if (!mounted) return;
    if (_notificationRevision != _notifications.revision) {
      _notificationRevision = _notifications.revision;
      _discard();
    }
    setState(() {});
  }

  bool get _notificationPending =>
      _notifications.pending ||
      BackgroundStreamingService.hasPendingChatNotificationTap;

  Future<void> _load() async {
    final generation = _generation;
    final candidate = await _store.claim();
    if (!mounted || generation != _generation) return;
    setState(() {
      _candidate = candidate;
      _loading = false;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final router = GoRouter.of(context);
    if (identical(router, _router)) return;
    _router?.routeInformationProvider.removeListener(_onNavigation);
    _router = router;
    router.routeInformationProvider.addListener(_onNavigation);
  }

  void _discard() {
    _candidate = null;
    _loading = false;
    _checking = false;
    _generation++;
    _store.clear();
    _storeRevision = _store.revision;
  }

  // Intent wins before asynchronous route parsing or row validation completes.
  void _onNavigation() => _discard();

  bool _ready(LocalDataIdentity identity, LocalDataPartitionState partition) =>
      partition.isReady &&
      partition.activeIdentity == identity &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;

  String _namespace(LocalDataIdentity identity) =>
      identity.namespace ?? 'guest';

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!PlatformUI.isMobile) return;
    if (state == AppLifecycleState.resumed) {
      // A later foreground crash cannot reuse a previous background snapshot.
      // The initial resume may arrive while the cold-start claim is reading.
      // Clear disk state without cancelling that in-memory startup claim.
      _store.clear(cancelClaim: false);
      return;
    }
    if (state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden) {
      return;
    }
    final identity = ref.read(localDataIdentityProvider);
    final partition = ref.read(localDataPartitionControllerProvider);
    if (!_ready(identity, partition) ||
        _store.hasOtherScreen ||
        ref.read(passwordRecoveryVisibleProvider)) {
      _discard();
      return;
    }
    // The route-information URI can stay Home after GoRouter.push. The
    // committed top route is the chat the user actually left open.
    final parts = _router!.state.uri.pathSegments;
    final id = parts.length == 2 && parts.first == 'chat'
        ? int.tryParse(parts.last)
        : null;
    if (id != null && id > 0) {
      _store.save(
        BackgroundChatRecord(
          id,
          _namespace(identity),
          DateTime.now().millisecondsSinceEpoch,
        ),
      );
    } else if (_candidate != null) {
      _store.save(_candidate!);
    } else {
      _store.clear();
      _storeRevision = _store.revision;
    }
  }

  bool _sameBoundary(
    int generation,
    LocalDataIdentity identity,
    LocalDataPartitionState partition,
  ) =>
      mounted &&
      !_notificationPending &&
      generation == _generation &&
      _storeRevision == _store.revision &&
      !_store.hasOtherScreen &&
      ref.read(localDataIdentityProvider) == identity &&
      identical(ref.read(localDataPartitionControllerProvider), partition) &&
      _ready(identity, partition) &&
      !ref.read(passwordRecoveryVisibleProvider) &&
      _router!.state.uri == Uri(path: HomeRoute.path);

  Future<void> _restore(
    int generation,
    BackgroundChatRecord record,
    LocalDataIdentity identity,
    LocalDataPartitionState partition,
  ) async {
    if (!_sameBoundary(generation, identity, partition)) {
      _checking = false;
      return;
    }
    final exists = await boundedOr<bool>(
      Future<bool>.sync(() async {
        final row = await ref
            .read(conversationRepositoryProvider)
            .getConversation(record.chatId);
        return row != null && !row.isDeleted;
      }),
      fallback: false,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.uiNavigationRedirectDegraded,
    );
    if (!_sameBoundary(generation, identity, partition)) return;
    if (ref.read(isAppLockedProvider) || !ref.read(isAppLockResolvedProvider)) {
      setState(() => _checking = false);
      return;
    }
    setState(() {
      _candidate = null;
      _checking = false;
    });
    if (exists) _router!.go(ChatRoute(record.chatId).location);
  }

  @override
  Widget build(BuildContext context) {
    if (!PlatformUI.isMobile) return widget.child;
    final identity = ref.watch(localDataIdentityProvider);
    final partition = ref.watch(localDataPartitionControllerProvider);
    ref.watch(localDataPartitionAccessProvider);
    final locked = ref.watch(isAppLockedProvider);
    final resolved = ref.watch(isAppLockResolvedProvider);
    final recovering = ref.watch(passwordRecoveryVisibleProvider);
    if (_storeRevision != _store.revision ||
        recovering ||
        _store.hasOtherScreen ||
        (_router?.state.uri ?? widget.location) != Uri(path: HomeRoute.path)) {
      // Do not clear the live chat's snapshot merely because it rebuilt.
      if (_candidate != null || _loading) _discard();
      _storeRevision = _store.revision;
    }
    final candidate = _candidate;
    if (!_notificationPending &&
        candidate != null &&
        _ready(identity, partition)) {
      if (candidate.namespace != _namespace(identity)) {
        _discard();
      } else if (resolved && !locked && !_checking) {
        _checking = true;
        final generation = _generation;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          unawaited(_restore(generation, candidate, identity, partition));
        });
      }
    }
    return widget.child;
  }

  @override
  void dispose() {
    _notifications.removeListener(_notificationChanged);
    WidgetsBinding.instance.removeObserver(this);
    _router?.routeInformationProvider.removeListener(_onNavigation);
    super.dispose();
  }
}

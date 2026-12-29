// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/chat/domain/repositories/message_repository.dart';
import '../../features/tasks/presentation/widgets/tasks_nav_row.dart';
import '../../services/agent/agent_run_notification_service.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../errors/exceptions.dart';
import 'app_routes.dart';
import 'notification_chat_target.dart';
import 'notification_open_timing.dart';
import 'notification_route_admission.dart';

/// Opens Tasks for a reminder that has no source chat.
StreamSubscription<int> listenForTaskNotificationTaps(
  BuildContext context,
  Stream<int> taskIds,
) => taskIds.listen((_) {
  if (context.mounted) unawaited(openTasksScreen(context));
});

/// Connects validated notification taps to the ordinary conversation route.
///
/// A desktop shell passes [restoreWindow]: the tap arrives while the window is
/// hidden or unfocused, so it is shown once the tap's route has committed.
StreamSubscription<SearchNavigationTarget> listenForChatNotificationTaps(
  BuildContext context,
  AgentRunNotificationService notifications, {
  Future<void> Function()? restoreWindow,
}) => notifications.tappedMessageTargets.listen((target) {
  if (!context.mounted) return;
  final admission = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(notificationRouteAdmissionProvider);
  Future<void> open() => openNotificationChat(context, target);
  if (restoreWindow == null) {
    unawaited(admission.run(open));
    return;
  }
  unawaited(
    admission.runAndRestore(open, restoreWindow).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      // The route is already committed; only exposing the window failed.
      AppLogger.instance.event(
        LogEvents.uiNotificationOpenDegraded,
        fields: {
          'reason': LogValue.token('window_restore'),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }),
  );
});

/// Shares global search's message target, with one validated route replacement.
Future<void> openNotificationChat(
  BuildContext context,
  SearchNavigationTarget target, {
  bool Function()? isCurrent,
}) async {
  if (!context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  final admission = container.read(notificationRouteAdmissionProvider);
  final revision = admission.revision;
  var resolved = await boundedOr<SearchNavigationTarget?>(
    NotificationOpenTiming.current?.measure(
          'target_lookup',
          () => container.read(notificationChatTargetProvider)(target),
        ) ??
        container.read(notificationChatTargetProvider)(target),
    fallback: null,
    within: InteractionBudgets.storage,
    onFailure: LogEvents.uiNotificationOpenDegraded,
    fields: {
      'errorCode': LogValue.errorCode(
        AppErrorCode.agentNotificationTargetUnavailable,
      ),
    },
  );
  if (!context.mounted ||
      (isCurrent != null && !isCurrent()) ||
      admission.revision != revision) {
    return;
  }
  if (resolved is PendingAgentNotificationTarget) {
    // Catch-up is a separate stream budget; storage lookup cannot cut it short.
    resolved = await resolved.resolve();
    if (!context.mounted ||
        (isCurrent != null && !isCurrent()) ||
        admission.revision != revision) {
      return;
    }
  }
  if (resolved is UnavailableAgentNotificationTarget) {
    admission.go(GoRouter.of(context), const HomeRoute().location);
    return;
  }
  if (resolved == null) return;
  final route = ChatRoute(
    resolved.conversationId,
    searchNavigationTarget: _NotificationMessageTarget(resolved),
  );
  admission.go(GoRouter.of(context), route.location, extra: route.extra);
}

/// URI restoration is consumed once, but each explicit tap must re-anchor even
/// after the reader has scrolled away from the very same notification target.
class _NotificationMessageTarget extends SearchNavigationTarget {
  _NotificationMessageTarget(SearchNavigationTarget target)
    : super(
        conversationId: target.conversationId,
        messageId: target.messageId,
        query: target.query,
        contentRange: target.contentRange,
      );

  @override
  bool sameNavigationAs(SearchNavigationTarget? other) =>
      identical(this, other);
}

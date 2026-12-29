// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../hermes/hermes_send_provider.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/log_fields.dart';
import 'providers/conversation_list_ports.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/app_feedback.dart';

/// Retains the original visible route without opening a consent dialog.
Future<HermesForegroundSend?> admitHermesSend(
  BuildContext context,
  ProviderContainer container,
  int conversationId, {
  required bool Function() callerIsCurrent,
  bool Function()? callerOwnsLifetime,
  bool showFailureFeedback = true,
  bool throwOnFailure = false,
}) async {
  final owner = _HermesSendLifetime(
    context,
    callerIsCurrent,
    callerOwnsLifetime ?? callerIsCurrent,
  );
  var stage = HermesSendAdmissionStage.identity;
  try {
    return await prepareHermesSend(
      container,
      conversationId,
      onFailure: (failedStage, error) => stage = failedStage,
      callerIsCurrent: () =>
          owner.isCurrent() &&
          !container.read(conversationListSendBlockedProvider(conversationId)),
    );
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.chatHermesSendBlocked,
      fields: {
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : AppErrorCode.hermesSendAdmissionFailed,
        ),
        if (error is LoggableError) ...error.fields,
        'stage': LogValue.token(stage.token),
      },
    );
    if (showFailureFeedback && context.mounted && callerIsCurrent()) {
      AppFeedback.warning(context, AppLocalizations.of(context)!.failedToSend);
    }
    if (throwOnFailure) {
      if (error is LoggableError) rethrow;
      throw HermesSendAdmissionException(stage, error);
    }
    return null;
  } finally {
    owner.dispose();
  }
}

final class _HermesSendLifetime with WidgetsBindingObserver {
  _HermesSendLifetime(
    this.context,
    this.callerIsCurrent,
    this.callerOwnsLifetime,
  ) {
    final root = Navigator.of(context, rootNavigator: true);
    var reachesRoot = false;
    var route = ModalRoute.of(context);
    while (route != null && !_parents.contains(route)) {
      _parents.add(route);
      final navigator = route.navigator;
      _navigators.add(navigator);
      if (identical(navigator, root)) {
        reachesRoot = true;
        break;
      }
      if (navigator == null) break;
      route = ModalRoute.of(navigator.context);
    }
    _lost = !reachesRoot || _parents.isEmpty || !_visible;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback(_observeRouteCoverage);
  }
  final BuildContext context;
  final bool Function() callerIsCurrent;
  final bool Function() callerOwnsLifetime;
  final _parents = <ModalRoute<dynamic>>[];
  final _navigators = <NavigatorState?>[];
  bool _lost = false;
  bool _finished = false;

  // Coverage can start and end while preparation is waiting on local storage.
  // Observe frames without requesting them, so a returned route cannot revive
  // the original pending action and no idle animation/timer is introduced.
  void _observeRouteCoverage(Duration elapsed) {
    if (_finished) return;
    isCurrent();
    WidgetsBinding.instance.addPostFrameCallback(_observeRouteCoverage);
  }

  void dispose() {
    _finished = true;
    WidgetsBinding.instance.removeObserver(this);
  }

  bool get _visible =>
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _lost = true;
  }

  bool isCurrent() {
    if (_lost) return false;
    if (!context.mounted ||
        !_visible ||
        !callerIsCurrent() ||
        !callerOwnsLifetime() ||
        !identical(ModalRoute.of(context), _parents.first)) {
      _lost = true;
      return false;
    }
    for (var i = 0; i < _parents.length; i++) {
      final route = _parents[i];
      if (!route.isActive ||
          !route.isCurrent ||
          !identical(route.navigator, _navigators[i]) ||
          route.navigator?.mounted != true) {
        _lost = true;
        return false;
      }
    }
    return true;
  }
}

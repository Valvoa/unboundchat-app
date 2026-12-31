// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/backend_build_profile.dart';
import '../../core/errors/exceptions.dart';
import '../../services/analytics/analytics_providers.dart';
import '../../services/analytics/analytics_service.dart'
    show TelemetryChoiceState;
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/sync/sync_unlock_state.dart';
import '../../services/update/update_provider.dart';

/// The one-time card that says the source code is open, in this start.
enum OpenSourceNewsCardState {
  /// Not for this person, answered earlier, or waiting for another start.
  absent,
  shown,

  /// Answered just now. No other card takes its place until the next start.
  closed,
}

final openSourceNewsProvider =
    AsyncNotifierProvider<OpenSourceNews, OpenSourceNewsCardState>(
      OpenSourceNews.new,
    );

/// Only for people who used the app before the news: finishing onboarding on
/// a version that has it tries to save [seenKey] too. The answer belongs to this
/// device, whatever account is in use; it is neither synced nor backed up nor
/// reported.
class OpenSourceNews extends AsyncNotifier<OpenSourceNewsCardState> {
  static const seenKey = 'open_source_news_seen';

  /// The person has something to decide in this start: the news waits.
  bool _waits = false;

  @override
  Future<OpenSourceNewsCardState> build() async {
    try {
      final update = updateNotifierProvider.select((state) => state.hasUpdate);
      final syncLocked = syncUnlockStateProvider.select(
        (state) => state.isUnlockRequired,
      );
      _waits =
          ref.read(update) ||
          ref.read(syncLocked) ||
          (BackendBuildProfile.selected.isConfigured &&
              ref.read(analyticsServiceProvider).telemetryChoice ==
                  TelemetryChoiceState.unanswered);
      ref.listen(update, _waitIf);
      ref.listen(syncLocked, _waitIf);
      final prefs = await SharedPreferences.getInstance();
      final isNews =
          (prefs.getBool('onboarding_completed') ?? false) &&
          !(prefs.getBool(seenKey) ?? false);
      return isNews && !_waits
          ? OpenSourceNewsCardState.shown
          : OpenSourceNewsCardState.absent;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiSectionUnavailable,
        localOnly: true,
        fields: {
          'entityKind': LogValue.token('open_source_news'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return OpenSourceNewsCardState.absent;
    }
  }

  void _waitIf(bool? _, bool decisionNeeded) {
    if (!decisionNeeded) return;
    _waits = true;
    if (state.value == OpenSourceNewsCardState.shown) {
      state = const AsyncData(OpenSourceNewsCardState.absent);
    }
  }

  /// Hides the card now and attempts to remember the choice locally.
  Future<void> close() {
    state = const AsyncData(OpenSourceNewsCardState.closed);
    return markSeen();
  }

  /// Best effort, independent of the card lifetime and onboarding completion.
  static Future<void> markSeen([SharedPreferences? preferences]) async {
    try {
      final prefs = preferences ?? await SharedPreferences.getInstance();
      if (!await prefs.setBool(seenKey, true)) {
        throw StateError('The news answer was not saved');
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        localOnly: true,
        fields: {
          'operation': LogValue.token('open_source_news_seen'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.boundedOperationFailed),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

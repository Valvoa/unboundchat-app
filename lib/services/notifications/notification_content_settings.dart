// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../hermes/hermes_preview_veto.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Whether system notifications may reveal chat or run details.
enum NotificationContentVisibility { showContent, anonymous }

/// Persists the device's notification privacy choice.
class NotificationContentSettingsNotifier
    extends Notifier<NotificationContentVisibility> {
  static const _key = 'notification_content_visibility';
  late Future<void> _loaded;

  @override
  NotificationContentVisibility build() {
    _loaded = _load();
    return NotificationContentVisibility.showContent;
  }

  Future<void> _load() async {
    try {
      // This choice is device-wide, so use the unscoped (Guest) store even
      // while an authenticated partition is active.
      final preferences = await ref.read(
        localDataSharedPreferencesProvider(const LocalDataIdentity.guest()),
      );
      if (!ref.mounted) return;
      final committedOff =
          await ref.read(hermesPreviewVetoProvider)?.isCommittedOff() ?? false;
      if (!ref.mounted) return;
      final savedOff = preferences.getString(_key) == 'anonymous';
      if (committedOff && !savedOff) {
        state = NotificationContentVisibility.anonymous;
        await _savePreference(NotificationContentVisibility.anonymous);
      }
      state = savedOff || committedOff
          ? NotificationContentVisibility.anonymous
          : NotificationContentVisibility.showContent;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunNotificationInitializationDegraded,
        fields: {'operation': LogValue.token('content_settings_load')},
        error: error,
        stackTrace: stackTrace,
      );
      if (!ref.mounted) return;
      // An unavailable store cannot prove that notification previews are safe.
      state = NotificationContentVisibility.anonymous;
    }
  }

  /// Wait for disk before posting, so a saved privacy choice cannot flash content.
  Future<NotificationContentVisibility> current() async {
    await _loaded;
    return state;
  }

  Future<void> setVisibility(NotificationContentVisibility visibility) async {
    final timer = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.agentRunNotificationInitializationStarted,
      fields: {
        'operation': LogValue.token('content_settings_save'),
        'visibility': LogValue.token(visibility.name),
      },
    );
    try {
      // Finish reading the saved choice so a failed write cannot discard it.
      await _loaded;
      await ref
          .read(hermesPreviewVetoProvider)
          ?.choose(visibility == NotificationContentVisibility.showContent);
      await _savePreference(visibility);
      if (ref.mounted) state = visibility;
      AppLogger.instance.event(
        LogEvents.agentRunNotificationInitializationOk,
        fields: {
          'operation': LogValue.token('content_settings_save'),
          'visibility': LogValue.token(visibility.name),
          'duration': LogValue.elapsed(timer.elapsed),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunNotificationInitializationFailed,
        fields: {
          'operation': LogValue.token('content_settings_save'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentReminderPrivacyFailed,
          ),
          'duration': LogValue.elapsed(timer.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  Future<void> _savePreference(NotificationContentVisibility visibility) async {
    final preferences = await ref.read(
      localDataSharedPreferencesProvider(const LocalDataIdentity.guest()),
    );
    if (!await preferences.setString(_key, visibility.name)) {
      throw StateError('Notification content preference write refused');
    }
  }
}

final notificationContentVisibilityProvider =
    NotifierProvider<
      NotificationContentSettingsNotifier,
      NotificationContentVisibility
    >(NotificationContentSettingsNotifier.new);

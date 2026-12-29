// SPDX-License-Identifier: MIT
import '../../../core/async/bounded.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/agent/task_reminder_binding.dart';
import '../../../services/notifications/notification_content_settings.dart';
import '../../../services/logging/log_events.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database_provider.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../shared/providers/app_localizations_provider.dart';
import '../../../services/agent/agent_reminder_service.dart';
import '../../../services/agent/agent_run_notification_settings.dart';
import 'tasks_repository.dart';

/// The local-notification scheduler task reminders go through.
final Provider<AgentReminderService> taskReminderServiceProvider =
    Provider<AgentReminderService>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final service = AgentReminderService(
        channelName: () => ref
            .read(appLocalizationsProvider)
            .agentPermissionCategoryDeviceNotification,
        channelDescription: () => ref
            .read(appLocalizationsProvider)
            .agentPermissionDescriptionDeviceNotification,
        owner: () =>
            TaskReminderBinding.ownerFor(ref.read(localDataIdentityProvider)),
        contentVisibility: () =>
            ref.read(notificationContentVisibilityProvider.notifier).current(),
        genericCopy: () => (
          title: ref.read(appLocalizationsProvider).notificationGenericTitle,
          body: ref.read(appLocalizationsProvider).notificationGenericBody,
        ),
        enabled: () => ref.read(agentRunNotificationsEnabledProvider),
      );
      ref.listen(notificationContentVisibilityProvider, (_, _) {
        runDetachedAction(
          event: LogEvents.agentRunNotificationCleanupDegraded,
          action: () async {
            if (!ref.mounted ||
                ref.read(localDataIdentityProvider) != identity) {
              return;
            }
            final repository = ref.read(tasksRepositoryProvider);
            if (repository case final TaskReminderReconciler reconciler) {
              await reconciler.reconcileTaskReminders();
            }
          },
        );
      });
      return service;
    });

/// Whether this device can schedule a task reminder at all (not on Linux).
final taskRemindersSupportedProvider = Provider<bool>((ref) {
  return ref.watch(taskReminderServiceProvider).supportsScheduling;
});

/// The saved task store shared by the runtime and the Tasks screen.
final Provider<TasksRepository> tasksRepositoryProvider =
    Provider<TasksRepository>((ref) {
      return DriftTasksRepository(
        ref.watch(databaseProvider),
        reminders: ref.watch(taskReminderServiceProvider),
        admission: ref.watch(localDataWorkAdmissionBarrierProvider),
      );
    });

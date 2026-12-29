// SPDX-License-Identifier: MIT
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';

class ReminderTasksRepository extends Mock
    implements TasksRepository, TaskReminderReconciler {
  @override
  Future<TaskReminderReconciliationReport> reconcileTaskReminders() async =>
      const TaskReminderReconciliationReport();
}

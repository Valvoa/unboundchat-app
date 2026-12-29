// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../chat/presentation/widgets/conversations_filter_row.dart';
import '../providers/tasks_screen_providers.dart';
import '../../../agent/data/providers/agent_engagement_provider.dart';

/// Keeps Tasks and its source chats on the same workspace navigator.
Future<void> openTasksScreen(BuildContext context) async {
  // The sidebar stays mounted on Tasks; another tap or reminder should not
  // leave a second Tasks page behind the chat.
  final router = GoRouter.of(context);
  if (router.routerDelegate.state.uri.path == TasksRoute.path) return;
  ProviderScope.containerOf(
    context,
    listen: false,
  ).read(agentEngagementProvider)('tasks_opened');
  await context.pushRoute<void>(const TasksRoute());
}

/// The Tasks entry in the chat list and the desktop sidebar (agent runtime
/// v2). Its count is what needs attention: tasks overdue or due today.
class TasksNavRow extends ConsumerWidget {
  /// Creates the row.
  const TasksNavRow({super.key});

  /// Key of the row.
  static const rowKey = ValueKey('runtimeTasks.navRow');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final now = ref.watch(chatNowProvider);
    // A badge-sized count: while loading or on failure it reads 0, and the
    // Tasks screen itself shows the error with a retry.
    final count = ref.watch(todayTasksCountProvider(localDay(now))).value ?? 0;
    return FilterRow(
      key: rowKey,
      icon: const Icon(AppIcons.listChecks, size: 18),
      label: l10n.runtimeTasksTitle,
      count: count,
      active: false,
      onTap: () => openTasksScreen(context),
    );
  }
}

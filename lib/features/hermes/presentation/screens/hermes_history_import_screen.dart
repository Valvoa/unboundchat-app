// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../hermes_history_import_controller.dart';
import 'hermes_history_import_view.dart';

/// The approved view, backed by the partition-owned history import controller.
class HermesHistoryImportScreen extends ConsumerWidget {
  const HermesHistoryImportScreen({required this.gatewayId, super.key});
  final String gatewayId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = hermesHistoryImportControllerProvider(gatewayId);
    final state = ref.watch(provider);
    final controller = ref.read(provider.notifier);
    unawaited(controller.open());
    return HermesHistoryImportView(
      state: state,
      onToggle: controller.toggle,
      onSelectAll: controller.selectAll,
      onClearSelection: controller.clearSelection,
      onImport: () => unawaited(controller.importSelected()),
      onCancel: () => unawaited(controller.cancel()),
      onResume: () => unawaited(controller.resume()),
      onRetry: () => unawaited(controller.reload()),
      onShowMore: () => unawaited(controller.showMore()),
    );
  }
}

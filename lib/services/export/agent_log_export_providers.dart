// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:drift/drift.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/database/database_provider.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../../features/workspace/data/workspace_providers.dart';
import '../agent/trace/agent_trace.dart';
import 'agent_log_export.dart';
import 'agent_log_export_source.dart';
import 'export_service.dart';

/// Account-bound callbacks consumed by the options dialog.
typedef AgentLogExportActions = ({
  Future<Uint8List> Function({
    int? conversationId,
    int? runId,
    required bool full,
  })
  prepare,
  Future<void> Function(Uint8List bytes, String subject) publish,
});

/// Availability includes scheduled runs whose chat link lives on their job.
final agentLogHasRunsProvider = Provider.autoDispose
    .family<Future<bool> Function(), int>((ref, conversationId) {
      final db = ref.watch(databaseProvider);
      final generation = ref.watch(exportGraphGenerationProvider);
      final runs = db.agentRuns;
      final occurrences = db.agentScheduleOccurrences;
      final jobs = db.agentScheduleJobs;
      final query =
          db.select(runs).join([
              leftOuterJoin(occurrences, occurrences.runId.equalsExp(runs.id)),
              leftOuterJoin(jobs, jobs.id.equalsExp(occurrences.jobId)),
            ])
            ..where(
              runs.isDeleted.equals(false) &
                  runs.runType.equals('chat').not() &
                  (runs.conversationId.equals(conversationId) |
                      jobs.conversationId.equals(conversationId)),
            )
            ..limit(1);
      return () async {
        if (!generation.isActive) throw const StaleExportOperationException();
        final rows = await query.get();
        if (!generation.isActive) throw const StaleExportOperationException();
        return rows.isNotEmpty;
      };
    });

/// Native share client, injectable without opening an operating-system sheet.
final agentLogShareClientProvider = Provider<SharePlus>(
  (_) => SharePlus.instance,
);

/// Platform boundary: desktop save picker or mobile share sheet.
final agentLogZipPublisherProvider =
    Provider<Future<void> Function(Uint8List, String)>((ref) {
      final generation = ref.watch(exportGraphGenerationProvider);
      final usesSaveDialog = ref
          .watch(exportPlatformAdapterProvider)
          .usesSaveDialog;
      final share = ref.watch(agentLogShareClientProvider);
      void check() {
        if (!generation.isActive ||
            ref.read(localDataPartitionAccessProvider) !=
                LocalDataPartitionAccess.ready) {
          throw const StaleExportOperationException();
        }
      }

      return (bytes, subject) async {
        check();
        final name =
            'agent_log_${DateTime.now().toUtc().microsecondsSinceEpoch}.zip';
        if (usesSaveDialog) {
          final path = await NativeDialogScope.run(
            () => FilePicker.saveFile(
              dialogTitle: subject,
              fileName: name,
              type: FileType.custom,
              allowedExtensions: ['zip'],
            ),
          );
          check();
          if (path != null) await File(path).writeAsBytes(bytes, flush: true);
        } else {
          await share.share(
            ShareParams(
              subject: subject,
              files: [
                XFile.fromData(bytes, mimeType: 'application/zip', name: name),
              ],
              fileNameOverrides: [name],
              // iPad needs a nonempty rectangle inside the presenting view.
              sharePositionOrigin: _shareOrigin(),
            ),
          );
        }
      };
    });

Rect? _shareOrigin() {
  final view = RendererBinding.instance.platformDispatcher.implicitView;
  if (view == null) return null;
  final size = view.physicalSize / view.devicePixelRatio;
  if (size.width <= 0 || size.height <= 0) return null;
  return Rect.fromLTWH(size.width / 2, size.height / 2, 1, 1);
}

/// Captures one owner for both preparation and publication. An account switch
/// invalidates these callbacks, even if a dialog still holds prepared bytes.
final agentLogExportActionsProvider = Provider<AgentLogExportActions>((ref) {
  final db = ref.watch(databaseProvider);
  final trace = ref.watch(agentTraceReaderProvider);
  final generation = ref.watch(exportGraphGenerationProvider);
  final barrier = ref.watch(localDataExportOperationBarrierProvider);
  final publish = ref.watch(agentLogZipPublisherProvider);
  final source = AgentLogExportSource(
    db,
    trace,
    () => ref.read(workspaceFileStoreProvider.future),
  );
  void check() {
    if (!generation.isActive ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw const StaleExportOperationException();
    }
  }

  Future<T> bound<T>(Future<T> Function() work) async {
    check();
    final lease = barrier.begin();
    try {
      final value = await work();
      check();
      return value;
    } finally {
      lease.release();
    }
  }

  return (
    prepare: ({int? conversationId, int? runId, required bool full}) =>
        bound(() async {
          final snapshot = await source.load(
            conversationId: conversationId,
            runId: runId,
          );
          check();
          final package = await PackageInfo.fromPlatform();
          check();
          if (full) snapshot['spills'] = await source.spills(snapshot);
          check();
          snapshot.addAll({
            'appVersion': '${package.version}+${package.buildNumber}',
            'exportedAt': DateTime.now().toUtc().toIso8601String(),
            'includeFullContent': full,
          });
          return compute(buildAgentLogZip, snapshot);
        }),
    publish: (bytes, subject) => bound(() => publish(bytes, subject)),
  );
});

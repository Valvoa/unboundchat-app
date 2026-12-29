// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/hermes/hermes_e2e_runtime.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/hermes/hermes_history_import_diagnostics.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../hermes/hermes_messenger_provider.dart';
import '../../hermes/drift_hermes_messenger_repository.dart';
import 'e2e_runtime_provider.dart';

export '../../../services/hermes/hermes_e2e_runtime.dart'
    show HermesE2eHistoryImports;
export '../../hermes/drift_hermes_messenger_repository.dart'
    show HermesHistoryImportRepository;

/// Uses the existing partition-bound runtime and repository, with no UI owner.
final hermesHistoryImportProvider = FutureProvider<HermesE2eRuntime>(
  (ref) => ref.watch(hermesE2eRuntimeProvider.future),
);

/// Matches the existing history repository's content-free diagnostic hook.
typedef HermesHistoryImportDiagnostics =
    void Function(LogEvent event, {required Map<String, LogValue> fields});

/// Concrete logging stays at the composition root, outside the Hermes kernel.
final hermesHistoryImportDiagnosticsProvider =
    Provider<HermesHistoryImportDiagnostics>(
      (ref) => recordHermesHistoryDiagnostic,
    );

/// Runtime/database boundary. Begin and control return the locally committed
/// state; connector control progress alone cannot prove local completion.
abstract interface class HermesHistoryImportPort {
  Future<List<Map<String, dynamic>>> checkpoints(String gateway);
  Future<Map<String, dynamic>> list(String gateway, String after);
  Future<Map<String, dynamic>> begin(
    String gateway,
    String session,
    String job,
    String run,
    int total,
  );
  Future<Map<String, dynamic>> page(String gateway, int conversation);
  Future<Map<String, dynamic>> control(
    String gateway,
    String command,
    String job,
  );
}

/// Construction reads no runtime: settings can observe saved progress offline.
final hermesHistoryImportPortProvider = Provider<HermesHistoryImportPort>(
  (ref) => _HistoryImportPort(ref, ref.watch(hermesE2eRepositoryProvider)),
);

class _HistoryImportPort implements HermesHistoryImportPort {
  _HistoryImportPort(this.ref, this.repository);
  final Ref ref;
  final DriftHermesMessengerRepository repository;
  Future<HermesE2eRuntime> get runtime =>
      ref.read(hermesHistoryImportProvider.future);
  @override
  Future<List<Map<String, dynamic>>> checkpoints(String gateway) =>
      repository.historyImportCheckpoints(gateway);
  @override
  Future<Map<String, dynamic>> list(String gateway, String after) async =>
      (await runtime).listHistory(gateway, after: after, limit: 20);
  @override
  Future<Map<String, dynamic>> begin(
    String gateway,
    String session,
    String job,
    String run,
    int total,
  ) async {
    final result = await (await runtime).beginHistoryImport(
      gateway,
      session: session,
      job: job,
      run: run,
      runTotal: total,
    );
    return _committed(gateway, result);
  }

  Future<Map<String, dynamic>> _committed(
    String gateway,
    Map<String, dynamic> result,
  ) async {
    final saved = (await checkpoints(
      gateway,
    )).firstWhere((c) => c['job'] == result['job']);
    return {
      ...result,
      'conversationId': saved['conversationId'],
      'state': saved['state'],
    };
  }

  @override
  Future<Map<String, dynamic>> page(String gateway, int conversation) async =>
      (await runtime).nextHistoryImportPage(gateway, conversation);
  @override
  Future<Map<String, dynamic>> control(
    String gateway,
    String command,
    String job,
  ) async {
    final result = await (await runtime).historyImportRequest(gateway, {
      'command': command,
      'job': job,
    });
    return _committed(gateway, result);
  }
}

/// Read-only import provenance for the existing disabled composer message.
final hermesImportedSourceProvider = StreamProvider.autoDispose
    .family<String?, int>((ref, id) async* {
      final db = ref.watch(databaseProvider);
      try {
        await for (final row in (db.select(
          db.conversations,
        )..where((t) => t.id.equals(id))).watchSingleOrNull()) {
          final settings = row?.agentSettings;
          final history = settings == null
              ? null
              : (jsonDecode(settings) as Map<String, dynamic>)['historyImport'];
          yield history is Map && history['readOnly'] == true
              ? history['importedFrom'] as String?
              : null;
        }
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.apiHistoryImportFailed,
          fields: {
            'operation': LogValue.token('composer_source'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
        rethrow;
      }
    });

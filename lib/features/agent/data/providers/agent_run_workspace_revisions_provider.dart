// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../revisions/data/providers/revision_compare_provider.dart';
import '../../../workspace/domain/workspace_path.dart';

/// Immutable metadata from one run's native workspace revision cohort.
/// It carries the captured partition graph, never bytes or cached content.
final class AgentRunWorkspaceRevision {
  const AgentRunWorkspaceRevision({
    required this.target,
    required this.revision,
    required this.sizeBytes,
    required this.createdAt,
    required this.deleted,
    this.legacyProjectRevisionId,
  });
  final RevisionCompareTarget target;
  final int revision;
  final int sizeBytes;
  final DateTime createdAt;
  final bool deleted;
  final int? legacyProjectRevisionId;
}

/// One bounded page and the exact total at the same SQLite read snapshot.
final class AgentRunWorkspaceRevisionPage {
  const AgentRunWorkspaceRevisionPage({
    required this.items,
    required this.total,
    required this.identity,
    required this.generation,
  });
  final LocalDataIdentity identity;
  final int generation;
  static const pageSize = 100;
  final List<AgentRunWorkspaceRevision> items;
  final int total;
}

/// Run id and zero-based page index. Internal chat image attachments are not
/// user-facing file changes. Other hidden outputs retain their history here;
/// filtering and page bounds both apply before metadata reaches Dart.
final agentRunWorkspaceRevisionsProvider = StreamProvider.autoDispose
    .family<AgentRunWorkspaceRevisionPage, (int, String, int)>(
      (ref, args) {
        final (runId, runSyncId, page) = args;
        if (page < 0 ||
            page > 0x7fffffff ~/ AgentRunWorkspaceRevisionPage.pageSize) {
          throw ArgumentError.value(page, 'page');
        }
        final db = ref.watch(databaseProvider);
        final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
        final identity = db.localDataIdentity;
        final generation = admission.graphGeneration;
        void current() {
          admission.requireGeneration(identity, generation);
        }

        return () async* {
          if (!ref.mounted) return;
          current();
          // The run UUID also fences local-id reuse across account restore/reset.
          const owner =
              "NOT (f.scope = 'chat' AND f.path GLOB '.images/*') AND "
              'r.origin_run_id = ? AND EXISTS ('
              'SELECT 1 FROM agent_runs a WHERE a.id = r.origin_run_id AND a.sync_id = ?)';
          final query = db.customSelect(
            'SELECT page.*, totals.revision_total FROM ('
            'SELECT COUNT(*) AS revision_total FROM workspace_file_revisions r '
            'JOIN workspace_files f ON f.id = r.file_id WHERE $owner) totals '
            'LEFT JOIN (SELECT f.file_uuid, f.scope, f.path, f.project_id, f.conversation_id, '
            'f.is_deleted, r.revision_number, r.size_bytes, r.created_at, r.id AS revision_id, '
            'r.legacy_project_file_revision_id FROM workspace_file_revisions r '
            'JOIN workspace_files f ON f.id = r.file_id WHERE $owner '
            'ORDER BY r.created_at DESC, r.id DESC LIMIT ? OFFSET ?) page ON 1 = 1 '
            'ORDER BY page.created_at DESC, page.revision_id DESC',
            variables: [
              Variable(runId),
              Variable(runSyncId),
              Variable(runId),
              Variable(runSyncId),
              const Variable(AgentRunWorkspaceRevisionPage.pageSize),
              Variable(page * AgentRunWorkspaceRevisionPage.pageSize),
            ],
            readsFrom: {
              db.workspaceFiles,
              db.workspaceFileRevisions,
              db.agentRuns,
            },
          );
          await for (final rows in query.watch()) {
            if (!ref.mounted) return;
            current();
            yield AgentRunWorkspaceRevisionPage(
              identity: identity,
              generation: generation,
              total: rows.isEmpty ? 0 : rows.first.read<int>('revision_total'),
              items: List.unmodifiable([
                for (final row in rows)
                  if (row.readNullable<String>('file_uuid') != null)
                    AgentRunWorkspaceRevision(
                      target: RevisionCompareTarget.workspace(
                        identity: identity,
                        generation: generation,
                        fileUuid: row.read<String>('file_uuid'),
                        scope: WorkspaceScopeBinding(
                          projectId: row.readNullable<int>('project_id'),
                          conversationId: row.readNullable<int>(
                            'conversation_id',
                          ),
                        ),
                        path: WorkspacePath.parse(
                          '/${row.read<String>('scope')}/${row.read<String>('path')}',
                        ),
                        displayName: WorkspacePath.parse(
                          '/${row.read<String>('scope')}/${row.read<String>('path')}',
                        ).name,
                      ),
                      revision: row.read<int>('revision_number'),
                      sizeBytes: row.read<int>('size_bytes'),
                      createdAt: row.read<DateTime>('created_at'),
                      deleted: row.read<bool>('is_deleted'),
                      legacyProjectRevisionId: row.readNullable<int>(
                        'legacy_project_file_revision_id',
                      ),
                    ),
              ]),
            );
          }
        }();
      },
      // A captured graph cannot recover by retrying after admission closes.
      // Surface its explicit refusal immediately; only a rebuilt owner may
      // query again. Transient database failures retain Riverpod's normal retry.
      retry: (retryCount, error) => error is LocalDataWorkAdmissionException
          ? null
          : ProviderContainer.defaultRetry(retryCount, error),
    );

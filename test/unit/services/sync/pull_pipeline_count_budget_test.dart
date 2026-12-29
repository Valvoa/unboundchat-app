// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

void main() {
  for (final v2 in [false, true]) {
    test(
      '50,000 incoming rows use one count request per table; v2=$v2',
      () async {
        final requests = <http.Request>[];
        final client = SupabaseClient(
          'https://example.invalid',
          'test',
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(
              request.method == 'HEAD' ? '' : '[]',
              200,
              request: request,
              headers: {
                'content-range': '*/50000',
                'content-type': 'application/json',
              },
            );
          }),
        );
        addTearDown(client.dispose);
        final db = createTestDatabase();
        addTearDown(db.close);
        final auth = MockSyncAuthService();
        when(() => auth.userId).thenReturn('count-owner');
        final state = SyncStateMachine(
          SentryService(analytics: AnalyticsService()),
        );
        addTearDown(state.dispose);
        final pull = PullPipeline(
          db: db,
          supabase: client,
          auth: auth,
          encryption: MockSyncEncryptionService(),
          queueManager: SyncQueueManager(db),
          cursors: CursorManager(db),
          state: state,
        );
        final since = DateTime.utc(2026, 1, 1, 0, 0, 0, 123);
        for (var call = 0; call < 2; call++) {
          final counts = await pull.getRemoteItemCounts(
            since,
            since,
            since,
            since,
            costEventSince: since,
            agentMemorySince: since,
            agentRunSince: since,
            typedCursors: v2
                ? {
                    for (final type in [
                      'folder',
                      'conversation',
                      'message',
                      'tool_data',
                      'cost_event',
                      'agent_memory',
                      'agent_run',
                    ])
                      type: SyncCursor.v2(BigInt.from(12)),
                  }
                : null,
            v2Horizon: v2 ? BigInt.from(35) : null,
          );
          expect(counts.values, everyElement(50000));
        }
        expect(requests, hasLength(14));
        for (final request in requests) {
          expect(request.method, 'HEAD');
          expect(request.headers['Prefer'], contains('count=exact'));
          expect(request.url.queryParameters['user_id'], 'eq.count-owner');
          if (v2) {
            expect(
              request.url.queryParametersAll['change_seq'],
              containsAll(['gt.12', 'lte.35']),
            );
            expect(request.url.queryParameters, isNot(contains('updated_at')));
          } else {
            expect(
              request.url.queryParameters['updated_at'],
              'gte.2026-01-01T00:00:01.000Z',
            );
          }
        }
      },
    );
  }
}

// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/agent/trace/drift_agent_trace_providers.dart';

import '../../../../helpers/test_database.dart';

void main() {
  test(
    'database-bound providers flush on disposal and use the same writer',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writerProvider = Provider<AgentTraceWriter>(
        createDriftAgentTraceWriter,
      );
      final readerProvider = Provider<AgentTraceReader>(
        createDriftAgentTraceReader,
      );
      final container = ProviderContainer(
        overrides: [databaseProvider.overrideWithValue(db)],
      );
      final writer = container.read(writerProvider);
      final reader = container.read(readerProvider);
      expect(identical(writer, container.read(writerProvider)), isTrue);
      writer.open(runId: 'dispose').record(AgentTraceKind.runStarted);
      container.dispose();
      await writer.flush();
      expect(await reader.forRun('dispose'), hasLength(1));
      expect(writer.lookup('dispose').enabled, isTrue);
      await db.close();
      expect(writer.lookup('dispose').enabled, isFalse);
    },
  );
}

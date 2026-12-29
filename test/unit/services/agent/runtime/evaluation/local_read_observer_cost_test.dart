// SPDX-License-Identifier: MIT
// The read observer runs inside the product's code-cell work deadline.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../../helpers/research_evaluation/evaluation_local_sources.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

void main() {
  test(
    'repeated slice reads load each stored revision once and stay exact',
    () async {
      final reads = EvaluationLocalReads();
      final path = WorkspacePath.parse('/chat/view.txt');
      final first = List.generate(9, (i) => 'first $i').join('\n');
      final second = List.generate(9, (i) => 'second $i').join('\n');
      var calls = 0;
      Map<String, Object?> slice(int offset) => {
        'name': 'read_file',
        'arguments_json': jsonEncode({
          'path': path.display,
          'offset': offset,
          'limit': 2,
        }),
      };
      final h = await ResearchEvaluationHarness.create(
        runId: 'local-read-observer-cost',
        localReads: reads,
        // One read per model step keeps the reads sequential, as they are
        // inside a code cell.
        reasoner: (_) async {
          final offset = const {0: 1, 1: 3, 2: 5, 4: 2}[calls++];
          return {
            'content': offset != null ? '' : 'Controlled reads completed.',
            'complete': offset == null,
            'tool_calls': [if (offset != null) slice(offset)],
          };
        },
      );
      try {
        final chat = await h.createChat();
        final scope = WorkspaceScopeBinding(conversationId: chat);
        Future<void> turn(String text) async {
          await h.facade.send(
            RuntimeSendRequest(
              conversationId: chat,
              isNewConversation: false,
              text: text,
              model: evaluationModel,
              identity: h.db.localDataIdentity,
            ),
          );
          await h.facade
              .watchTurn(chat)
              .firstWhere((s) => !s.active && s.lastStopReason != null)
              .timeout(const Duration(seconds: 20));
        }

        Future<void> write(String text) => h.files.writeBytes(
          scope,
          path,
          Uint8List.fromList(utf8.encode(text)),
          mimeType: 'text/plain',
          actor: WorkspaceActor.user,
        );

        await write(first);
        await turn('Read three slices of the supplied view.');
        expect(
          reads.receipts,
          hasLength(3),
          reason: jsonEncode(reads.receipts),
        );
        expect(reads.revisionViewLoads, 1);
        final firstDigest = sha256.convert(utf8.encode(first)).toString();
        for (final receipt in reads.receipts) {
          expect(receipt['sha256'], firstDigest);
          expect(receipt['slice_matches_seed'], true);
          expect(receipt['identity_stable'], true);
        }

        await write(second);
        await turn('Read the rewritten view once more.');
        expect(
          reads.receipts,
          hasLength(4),
          reason: jsonEncode(reads.receipts),
        );
        expect(reads.revisionViewLoads, 2, reason: 'a new revision reloads');
        final last = reads.receipts.last;
        expect(last['sha256'], sha256.convert(utf8.encode(second)).toString());
        expect(last['slice_matches_seed'], true);
        expect(last['identity_stable'], true);
        expect(last['revision'], isNot(reads.receipts.first['revision']));
      } finally {
        await h.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}

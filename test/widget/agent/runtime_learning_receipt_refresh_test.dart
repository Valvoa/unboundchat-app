// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_keys.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_learning_receipts.dart';

import '../../helpers/test_app.dart';
import '../../helpers/service_failure_logs.dart';

const _first = LearningAction(
  kind: LearningActionKind.memoryAdded,
  label: 'Memory updated',
  memoryUndoJson: {
    'target': 'memory',
    'before': ['Original'],
    'after': ['First change'],
  },
);
const _second = LearningAction(
  kind: LearningActionKind.userProfileAdded,
  label: 'Memory updated',
  memoryUndoJson: {
    'target': 'user',
    'before': ['First change'],
    'after': ['Second change'],
  },
);
const _proposal = LearningAction(
  kind: LearningActionKind.memoryProposalStaged,
  label: 'Memory proposal',
  proposalJson: {
    'target': 'memory',
    'operations': [
      {'action': 'replace', 'old_text': 'Original', 'content': 'First change'},
    ],
    'summary': 'A proposal',
  },
);

void main() {
  testWidgets('undo keeps a refreshed remaining action available', (
    tester,
  ) async {
    // Independent stores allow either undo without a snapshot conflict.
    final source = _RefreshingSource([_first, _second]);
    await _pump(tester, source);
    await _open(tester, 0);
    await tester.tap(
      find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
    );
    await tester.pumpAndSettle();
    expect(source.undone, [_first]);
    await _close(tester);

    // The coordinator removes A and deserializes B at its new index, 0.
    await _open(tester, 0);
    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
    );
    await tester.pumpAndSettle();
    expect(source.undone.map((action) => action.toJson()), [
      _first.toJson(),
      _second.toJson(),
    ]);
  });

  testWidgets('approved proposal leaves its applied memory action undoable', (
    tester,
  ) async {
    final source = _RefreshingSource([_proposal]);
    await _pump(tester, source);
    await _open(tester, 0);
    await tester.tap(
      find.byKey(const ValueKey(RuntimeActivityKeys.receiptApprove)),
    );
    await tester.pumpAndSettle();
    expect(source.approved, [_proposal]);
    await _close(tester);

    await _open(tester, 0);
    expect(
      find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey(RuntimeActivityKeys.receiptUndo)),
    );
    await tester.pumpAndSettle();
    expect(source.undone.single.toJson(), _first.toJson());
  });

  testWidgets('applied memory snapshots appear in the existing diff', (
    tester,
  ) async {
    await _pump(tester, _RefreshingSource([_second]));
    await _open(tester, 0);
    expect(find.text('− First change'), findsOneWidget);
    expect(find.text('+ Second change'), findsOneWidget);
  });

  testWidgets('invalid memory snapshots show a content-free logged error', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    await _pump(
      tester,
      _RefreshingSource([
        const LearningAction(
          kind: LearningActionKind.memoryAdded,
          label: 'Memory updated',
          memoryUndoJson: {
            'target': 'memory',
            'before': ['private-canary'],
            'after': 'private-canary',
          },
        ),
      ]),
    );
    await _open(tester, 0);
    expect(find.text("Couldn't load this section"), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.render_section.degraded'),
          contains('section=runtime_learning_diff'),
          contains('errorCode=async_read_failed'),
          contains('errorType=ApplicationError'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
    expect(tester.takeException(), isNull);
  });
}

Future<void> _pump(WidgetTester tester, _RefreshingSource source) async {
  addTearDown(source.updates.close);
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        runtimeLearningReceiptSourceProvider.overrideWithValue(source),
      ],
      child: Scaffold(
        body: Consumer(
          builder: (context, ref, child) => RuntimeLearningReceiptRows(
            receipts: ref.watch(runtimeLearningReceiptsProvider(7)).value ?? [],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _open(WidgetTester tester, int index) async {
  await tester.tap(
    find.byKey(ValueKey(RuntimeActivityKeys.receipt('job-1', index))),
  );
  await tester.pumpAndSettle();
}

Future<void> _close(WidgetTester tester) async {
  Navigator.of(tester.element(find.byType(RuntimeLearningChangeSheet))).pop();
  await tester.pumpAndSettle();
}

class _RefreshingSource implements RuntimeLearningReceiptSource {
  _RefreshingSource(this.actions);

  List<LearningAction> actions;
  final updates = StreamController<List<LearningReceipt>>();
  final undone = <LearningAction>[];
  final approved = <LearningAction>[];

  LearningReceipt get receipt => LearningReceipt(
    jobUuid: 'job-1',
    conversationId: 7,
    turnRunId: 41,
    status: 'completed',
    actions: actions,
    createdAt: DateTime.utc(2026),
  );

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) async* {
    yield [receipt];
    yield* updates.stream;
  }

  @override
  Future<RuntimeLearningChange?> loadChange(
    LearningReceipt receipt,
    LearningAction action,
  ) async => null;

  @override
  Future<void> undo(LearningReceipt receipt, LearningAction action) async {
    undone.add(action);
    _resolve(action);
  }

  @override
  Future<void> approveProposal(
    LearningReceipt receipt,
    LearningAction action,
  ) async {
    approved.add(action);
    actions = [...actions, _first];
    _resolve(action);
  }

  void _resolve(LearningAction action) {
    final index = actions.indexWhere(
      (candidate) =>
          jsonEncode(candidate.toJson()) == jsonEncode(action.toJson()),
    );
    actions = [...actions]..removeAt(index);
    // A database watch publishes newly decoded actions, not the old instances.
    actions = LearningReceipt.fromJson(receipt.toJson()).actions;
    updates.add([receipt]);
  }
}

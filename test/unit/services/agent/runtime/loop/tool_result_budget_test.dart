// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_result_budget.dart';

class _Files extends Fake implements WorkspaceFileStore {
  final saved = <String, String>{};
  final absentOnly = <bool>[];
  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    bool createOnly = false,
    void Function()? beforePublication,
    int? originRunId,
    String? mimeType,
  }) async {
    absentOnly.add(expectation.requiresAbsent);
    expectation.check(
      currentUuid: saved.containsKey(path.display) ? 'result' : null,
      currentRevision: saved.containsKey(path.display) ? 1 : null,
    );
    saved[path.display] = content;
    return WorkspaceEntry(
      fileUuid: 'result',
      path: path,
      kind: WorkspaceEntryKind.file,
      sizeBytes: content.length,
      revision: 1,
      updatedAt: DateTime.utc(2026),
    );
  }
}

RuntimeToolSpec _spec(String name, {int? limit}) => RuntimeToolSpec(
  name: name,
  functionSchema: const {},
  binding: KernelDirectBinding(name),
  parallelClass: ToolParallelClass.parallelSafe,
  effectClass: ToolEffectClass.readOnly,
  kernelNames: {name},
  familyId: 'test',
  resultSpillChars: limit,
);

void main() {
  test('spill publications share only their owning turn scope', () async {
    final files = _Files();
    const budget = ToolResultBudget(defaultResultChars: 1000);
    final turn = Object();
    for (final owner in [turn, turn, Object()]) {
      await budget.apply(
        spec: _spec('execute_code'),
        toolCallId: 'same',
        content: 'large ' * 1000,
        batchCharsSoFar: 0,
        files: files,
        scope: const WorkspaceScopeBinding(conversationId: 1),
        turnOwner: owner,
      );
    }
    final scopes = files.saved.keys
        .map((p) => p.split('/').last.split('_').first)
        .toList();
    expect(scopes[0], scopes[1]);
    expect(scopes[2], isNot(scopes[0]));
    expect(files.saved, hasLength(3));
    expect(files.absentOnly, everyElement(isTrue));
  });

  test(
    'spill references remain immutable across turns and sanitized IDs',
    () async {
      final files = _Files();
      const budget = ToolResultBudget(defaultResultChars: 1000);
      final outputs = <String>[];
      final raw = ['old ' * 1000, 'new ' * 1000, 'third ' * 1000];
      for (var i = 0; i < raw.length; i++) {
        outputs.add(
          await budget.apply(
            spec: _spec('execute_code'),
            toolCallId: i == 2 ? 'call?a' : 'call/a',
            content: raw[i],
            batchCharsSoFar: 0,
            files: files,
            scope: const WorkspaceScopeBinding(conversationId: 1),
            turnOwner: Object(),
          ),
        );
      }
      expect(files.saved, hasLength(3));
      expect(files.absentOnly, everyElement(isTrue));
      for (var i = 0; i < raw.length; i++) {
        final path = files.saved.keys.elementAt(i);
        expect(outputs[i], contains(path));
        expect(files.saved[path], raw[i]);
      }
    },
  );

  test(
    'remember earlier batch usage when the caller starts a fresh batch',
    () async {
      const budget = ToolResultBudget();
      final owner = Object();
      final files = _Files();
      Future<String> apply(int used) => budget.apply(
        spec: _spec('other'),
        toolCallId: 'earlier',
        content: 'hello',
        batchCharsSoFar: used,
        files: files,
        scope: const WorkspaceScopeBinding(conversationId: 1),
        turnOwner: owner,
      );
      expect((await apply(199999)).length, lessThanOrEqualTo(1));
      expect(await apply(0), isEmpty);
    },
  );
  test('custom settings cannot lift the model hard ceilings', () async {
    const budget = ToolResultBudget(
      defaultResultChars: 500000,
      turnBudgetChars: 500000,
    );
    final files = _Files();
    final output = await budget.apply(
      spec: _spec('other'),
      toolCallId: 'large',
      content: 'some words ' * 30000,
      batchCharsSoFar: 0,
      files: files,
      scope: const WorkspaceScopeBinding(conversationId: 1),
    );
    expect(output.length, lessThanOrEqualTo(100000));
    final owner = Object();
    final outputs = <String>[];
    for (var i = 0; i < 4; i++) {
      outputs.add(
        await budget.apply(
          spec: _spec('other'),
          toolCallId: 'next$i',
          content: 'some text ' * 9000,
          batchCharsSoFar: 0,
          files: files,
          scope: const WorkspaceScopeBinding(conversationId: 1),
          turnOwner: owner,
        ),
      );
    }
    expect(outputs.fold(0, (n, s) => n + s.length), lessThanOrEqualTo(200000));
  });

  test(
    'one turn shares its budget across fresh and concurrent batches',
    () async {
      const budget = ToolResultBudget();
      final owner = Object();
      final files = _Files();
      Future<String> apply(Object turn, int i) => budget.apply(
        spec: _spec('tool$i'),
        toolCallId: '$i',
        content: 'some text ' * 9000,
        batchCharsSoFar: 0,
        files: files,
        scope: const WorkspaceScopeBinding(conversationId: 1),
        turnOwner: turn,
      );
      final outputs = await Future.wait(
        List.generate(5, (i) => apply(owner, i)),
      );
      expect(
        outputs.fold(0, (n, output) => n + output.length),
        lessThanOrEqualTo(200000),
      );
      expect((await apply(Object(), 99)).length, 90000);
    },
  );

  test('null spill limits cannot bypass result or shared budget', () async {
    final files = _Files();
    const budget = ToolResultBudget();
    var total = 0;
    for (final name in ['unknown', 'execute_code', 'read_file', 'mcp__test']) {
      final output = await budget.apply(
        spec: _spec(name),
        toolCallId: name,
        content: 'normal text ' * 100000,
        batchCharsSoFar: total,
        files: files,
        scope: const WorkspaceScopeBinding(conversationId: 1),
      );
      expect(
        output.length,
        lessThanOrEqualTo(name.startsWith('mcp__') ? 50000 : 100000),
      );
      total += output.length;
      expect(total, lessThanOrEqualTo(200000));
    }
    expect(files.saved, hasLength(4));
  });
  test('base64 is backed by a file even below the spill threshold', () async {
    final files = _Files();
    final raw = jsonEncode({'stdout': base64Encode(List.filled(500, 0))});
    final output = await const ToolResultBudget().apply(
      spec: _spec('execute_code'),
      toolCallId: 'binary',
      content: raw,
      batchCharsSoFar: 0,
      files: files,
      scope: const WorkspaceScopeBinding(conversationId: 1),
    );
    expect(output, isNot(contains('A' * 256)));
    expect(output, contains(files.saved.keys.single));
    expect(files.saved.values.single, raw);
  });
  test(
    'every byte of the note and preview counts, including no workspace',
    () async {
      for (final chat in [null, 1]) {
        for (final remaining in [0, 1, 8, 128, 2000]) {
          final output = await const ToolResultBudget().apply(
            spec: _spec('other'),
            toolCallId: 'small',
            content: 'large text ' * 1000,
            batchCharsSoFar: 200000 - remaining,
            files: _Files(),
            scope: WorkspaceScopeBinding(conversationId: chat),
          );
          expect(output.length, lessThanOrEqualTo(remaining));
        }
      }
    },
  );
}

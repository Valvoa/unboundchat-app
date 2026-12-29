// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/session/session_wire_serializer.dart';
import 'package:unboundchat/services/agent/runtime/session/session_image_budget.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';

class _Media implements SessionMediaResolver {
  int calls = 0;
  @override
  Future<ImageAttachment?> image(SessionImagePart part) async {
    calls++;
    return ImageAttachment(
      base64Data: base64Encode(
        utf8.encode(part.file.fileUuid.split('-').first),
      ),
      mimeType: 'image/png',
    );
  }
}

const _model = UnifiedModel(
  id: 'test',
  name: 'Test',
  provider: ApiProviderType.openRouter,
  supportsVision: true,
);
SessionMessage _row(
  int id,
  SessionRole role, {
  List<SessionContentPart> content = const [],
  List<SessionToolCall> calls = const [],
  String? call,
  int? run,
}) => SessionMessage(
  id: id,
  sessionId: 1,
  seq: id,
  role: role,
  kind: SessionMessageKind.normal,
  content: content,
  toolCalls: calls,
  toolCallId: call,
  turnRunId: run,
  active: true,
  createdAt: DateTime.utc(2026),
);
SessionImagePart _image(String id) => SessionImagePart(
  file: WorkspaceFileRef(
    fileUuid: id,
    path: WorkspacePath.parse('/chat/$id.png'),
  ),
  mimeType: 'image/png',
);
Future<List<ChatMessage>> _wire(
  List<SessionMessage> rows, {
  bool tools = true,
}) => SessionWireSerializer(media: _Media()).toChatMessages(
  systemPrompt: '',
  active: rows,
  model: _model,
  attachmentsAsText: false,
  supportsTools: tools,
);

void main() {
  test(
    'image budget retains selected bytes only and skips unavailable copies',
    () async {
      final parts = [for (var i = 0; i < 20; i++) _image('image$i')];
      final media = _Media();
      final budget = SessionImageBudget();
      await budget.prepare([_row(1, SessionRole.user, content: parts)], (
        part,
      ) async {
        if (identical(part, parts.last)) return null;
        return media.image(part);
      });
      expect(media.calls, 4);
      expect(parts.where((part) => budget.image(part) != null), hasLength(4));
      expect(budget.image(parts.first), isNull);
      expect(budget.omission(parts.first), contains('Older image omitted'));
      expect(budget.image(parts.last), isNull);
      expect(budget.omission(parts.last), isNull);
    },
  );

  for (final vision in [true, false]) {
    test('historical image resolution is bounded vision=$vision', () async {
      final media = _Media();
      final wire = await SessionWireSerializer(media: media).toChatMessages(
        systemPrompt: '',
        active: [
          _row(
            1,
            SessionRole.user,
            content: [for (var i = 0; i < 20; i++) _image('image$i')],
          ),
        ],
        model: UnifiedModel(
          id: 'test',
          name: 'Test',
          provider: ApiProviderType.openRouter,
          supportsVision: vision,
        ),
        attachmentsAsText: false,
        supportsTools: true,
      );
      expect(media.calls, vision ? 4 : 0);
      expect(wire.expand((r) => r.images), hasLength(vision ? 4 : 0));
      expect(
        wire.last.content,
        contains(vision ? 'Older image omitted' : 'not visible to this model'),
      );
    });
  }

  for (final tools in [true, false]) {
    test(
      'synthetic results and separators share the hard cap tools=$tools',
      () async {
        final wire = await _wire([
          _row(
            1,
            SessionRole.assistant,
            run: 12,
            calls: [
              for (final id in ['one', 'two', 'missing'])
                SessionToolCall(id: id, name: 'read_file', argumentsJson: '{}'),
            ],
          ),
          _row(
            2,
            SessionRole.tool,
            run: 12,
            call: 'one',
            content: [SessionTextPart('plain text ' * 11000)],
          ),
          _row(
            3,
            SessionRole.tool,
            run: 12,
            call: 'two',
            content: [SessionTextPart('plain text ' * 11000)],
          ),
        ], tools: tools);
        final chars = tools
            ? wire
                  .where((r) => r.role == 'tool')
                  .fold(0, (n, r) => n + r.content.length)
            : wire.last.content.length;
        expect(chars, lessThanOrEqualTo(200000));
      },
    );
  }

  test('orphan tool images cannot evict a visible user image', () async {
    final wire = await _wire([
      _row(1, SessionRole.user, content: [_image('visible')]),
      for (var i = 0; i < 4; i++)
        _row(
          i + 2,
          SessionRole.tool,
          call: 'orphan$i',
          content: [_image('orphan$i')],
        ),
    ]);
    expect(wire.expand((r) => r.images), hasLength(1));
    expect(wire.last.content, isNot(contains('Older image omitted')));
  });

  test(
    'last four distinct hashes survive, with each attached just once',
    () async {
      final rows = [
        _row(
          1,
          SessionRole.user,
          content: [
            _image('old'),
            _image('two'),
            _image('three'),
            _image('four'),
            _image('five'),
            _image('five-copy'),
          ],
        ),
      ];
      final wire = await _wire(rows);
      expect(wire.last.images, hasLength(4));
      expect(wire.last.content, contains('Older image omitted: /chat/old.png'));
      expect(wire.last.content, contains('already visible'));
      expect(
        wire.last.images.map((i) => utf8.decode(base64Decode(i.base64Data))),
        ['two', 'three', 'four', 'five'],
      );
      final reload = await _wire([
        ...rows,
        _row(2, SessionRole.assistant),
        _row(3, SessionRole.user, content: [_image('old-reload')]),
      ]);
      expect(reload.expand((r) => r.images), hasLength(4));
      expect(
        reload
            .expand((r) => r.images)
            .any((i) => utf8.decode(base64Decode(i.base64Data)) == 'old'),
        isTrue,
      );
    },
  );
  test(
    'legacy results obey per-result and per-turn caps across batches',
    () async {
      for (final tools in [false, true]) {
        final rows = <SessionMessage>[_row(1, SessionRole.user)];
        for (var i = 0; i < 5; i++) {
          rows.add(
            _row(
              2 + i * 2,
              SessionRole.assistant,
              calls: [
                SessionToolCall(
                  id: 'c$i',
                  name: i == 0 ? 'read_file' : 'execute_code',
                  argumentsJson: '{}',
                ),
              ],
            ),
          );
          rows.add(
            _row(
              3 + i * 2,
              SessionRole.tool,
              call: 'c$i',
              run: 12,
              content: [SessionTextPart('plain prose ' * 20000)],
            ),
          );
        }
        final wire = await _wire(rows, tools: tools);
        final text = wire.skip(1).fold(0, (n, row) => n + row.content.length);
        // Flattened assistant tool-call notices also have a small fixed cost.
        expect(text, lessThanOrEqualTo(200500));
        if (tools) {
          expect(
            wire
                .where((r) => r.role == 'tool')
                .every((r) => r.content.length <= 100000),
            isTrue,
          );
          expect(
            wire
                .where((r) => r.role == 'tool')
                .fold(0, (n, r) => n + r.content.length),
            200000,
          );
        }
        final next = await _wire([
          ...rows,
          _row(100, SessionRole.user),
          _row(
            101,
            SessionRole.assistant,
            calls: const [
              SessionToolCall(
                id: 'next',
                name: 'read_file',
                argumentsJson: '{}',
              ),
            ],
          ),
          _row(
            102,
            SessionRole.tool,
            run: 13,
            call: 'next',
            content: const [SessionTextPart('new answer')],
          ),
        ]);
        expect(next.last.content, 'new answer');
      }
    },
  );
  test(
    'saved nested envelopes and byte fields cannot replay binary text',
    () async {
      final raw = jsonEncode({
        'rpc': {'content_base64': 'AQID'},
        'stdout': 'A' * 2000,
        'image': 'data:image/png;base64,AQID',
      });
      final wire = await _wire([
        _row(
          1,
          SessionRole.assistant,
          calls: const [
            SessionToolCall(id: 'c', name: 'execute_code', argumentsJson: '{}'),
          ],
        ),
        _row(2, SessionRole.tool, call: 'c', content: [SessionTextPart(raw)]),
      ]);
      expect(wire.last.content, isNot(contains('AQID')));
      expect(wire.last.content, isNot(contains('A' * 256)));
      expect(wire.last.content, contains('Binary data omitted'));
    },
  );
}

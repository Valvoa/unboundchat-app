// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/session/session_wire_serializer.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';

class _Media implements SessionMediaResolver {
  @override
  Future<ImageAttachment?> image(SessionImagePart part) async =>
      part.file.fileUuid == 'missing'
      ? null
      : const ImageAttachment(base64Data: 'YWJj', mimeType: 'image/png');
}

class _AttachmentText implements SessionAttachmentTextResolver {
  _AttachmentText([String? text, this.note]) : value = text ?? 'x' * 70000;
  final String value;
  final String? note;
  @override
  Future<SessionAttachmentText?> text(SessionAttachmentPart part) async {
    if (part.mimeType.startsWith('audio/')) {
      throw StateError('audio_must_not_be_extracted_as_document');
    }
    return SessionAttachmentText(
      text: value,
      totalLength: value.length,
      note: note,
    );
  }
}

void main() {
  final serializer = SessionWireSerializer(media: _Media());
  const model = UnifiedModel(
    id: 'anthropic/claude',
    name: 'Claude',
    provider: ApiProviderType.openRouter,
    supportsVision: true,
  );
  const plain = UnifiedModel(
    id: 'text',
    name: 'Text',
    provider: ApiProviderType.openRouter,
  );
  final image = SessionImagePart(
    file: WorkspaceFileRef(
      fileUuid: 'img',
      path: WorkspacePath.parse('/chat/picture.png'),
    ),
    mimeType: 'image/png',
  );
  final missing = SessionImagePart(
    file: WorkspaceFileRef(
      fileUuid: 'missing',
      path: WorkspacePath.parse('/chat/gone.png'),
    ),
    mimeType: 'image/png',
  );

  SessionMessage row(
    int seq,
    SessionRole role,
    List<SessionContentPart> content, {
    List<SessionToolCall> calls = const [],
    String? callId,
    String? toolName,
    SessionMessageKind kind = SessionMessageKind.normal,
    bool active = true,
  }) => SessionMessage(
    id: seq,
    sessionId: 1,
    seq: seq,
    role: role,
    kind: kind,
    content: content,
    toolCalls: calls,
    toolCallId: callId,
    toolName: toolName,
    active: active,
    createdAt: DateTime(2026),
  );

  test(
    'a long history with broken calls stays valid on repeated sends',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final history = <SessionMessage>[];
      var seq = 0;
      for (var i = 0; i < 20; i++) {
        history.add(row(++seq, SessionRole.user, [SessionTextPart('user $i')]));
        history.add(
          row(++seq, SessionRole.assistant, [SessionTextPart('answer $i')]),
        );
      }
      history.add(
        row(
          ++seq,
          SessionRole.assistant,
          const [],
          calls: const [
            SessionToolCall(
              id: 'call1',
              name: 'read_file',
              argumentsJson: '{}',
            ),
            SessionToolCall(
              id: 'call2',
              name: 'read_file',
              argumentsJson: 'broken',
            ),
          ],
        ),
      );
      for (final id in ['call1', 'call2']) {
        history.add(
          row(++seq, SessionRole.tool, const [
            SessionTextPart('{"error":"arguments invalid"}'),
          ], callId: id),
        );
      }
      history.add(
        row(++seq, SessionRole.assistant, const [SessionTextPart('  ')]),
      );
      history.add(
        row(++seq, SessionRole.user, const [SessionTextPart('next')]),
      );
      expect(history.length + 1, 46); // Includes the system message.
      expect(history.where((r) => r.role == SessionRole.user).length, 21);
      expect(history.where((r) => r.role == SessionRole.assistant).length, 22);
      expect(history.where((r) => r.role == SessionRole.tool).length, 2);
      for (var send = 0; send < 3; send++) {
        final messages = await serializer.toChatMessages(
          systemPrompt: 'system',
          active: history,
          model: model,
          attachmentsAsText: false,
          supportsTools: true,
        );
        final request = buildStreamRequest(
          modelId: model.id,
          messages: messages,
          temperature: 0.7,
          maxTokens: 1024,
          tools: List.generate(
            10,
            (i) => {
              'type': 'function',
              'function': {
                'name': i == 0 ? 'read_file' : 'tool_$i',
                'parameters': {'type': 'object', 'properties': {}},
              },
            },
          ),
        );
        expect(request['tools'], hasLength(10));
        final pending = <String>{};
        for (final message in request['messages'] as List) {
          if (message['role'] == 'tool') {
            expect(pending.remove(message['tool_call_id']), isTrue);
          } else {
            expect(pending, isEmpty);
            final calls = message['tool_calls'] as List? ?? [];
            pending.addAll(calls.map((c) => c['id'] as String));
            if (message['role'] == 'assistant' && calls.isEmpty) {
              final content = message['content'];
              final text = content is String
                  ? content
                  : (content as List).map((p) => p['text'] ?? '').join();
              expect(text.trim(), isNotEmpty);
            }
          }
        }
        expect(pending, isEmpty);
        history.add(row(++seq, SessionRole.assistant, const []));
        history.add(
          row(++seq, SessionRole.user, const [SessionTextPart('retry')]),
        );
      }
      expect(
        logs.join(),
        contains('event=agent.runtime_serialization.degraded'),
      );
    },
  );

  test(
    'ambiguous or invalid saved call identities are omitted honestly',
    () async {
      final messages = await serializer.toChatMessages(
        systemPrompt: 'system',
        active: [
          row(
            1,
            SessionRole.assistant,
            const [],
            calls: const [
              SessionToolCall(
                id: 'same',
                name: 'read_file',
                argumentsJson: '{}',
              ),
              SessionToolCall(
                id: 'same',
                name: 'write_file',
                argumentsJson: '{}',
              ),
              SessionToolCall(id: '', name: '', argumentsJson: '{}'),
            ],
          ),
          row(2, SessionRole.tool, const [
            SessionTextPart('unknown'),
          ], callId: 'same'),
        ],
        model: model,
        attachmentsAsText: false,
        supportsTools: true,
      );
      expect(messages.where((m) => m.role == 'tool'), isEmpty);
      expect(messages.last.toolCalls, isNull);
      expect(messages.last.content, contains('outcome unknown'));
    },
  );

  for (final supportsAudio in [false, true]) {
    for (final asText in [false, true]) {
      test(
        'audio stays text plus a file pointer; supportsAudio=$supportsAudio asText=$asText',
        () async {
          final messages =
              await SessionWireSerializer(
                media: _Media(),
                attachments: _AttachmentText(),
              ).toChatMessages(
                systemPrompt: 'system',
                model: UnifiedModel(
                  id: 'audio-test',
                  name: 'Audio test',
                  provider: ApiProviderType.openRouter,
                  supportsAudio: supportsAudio,
                ),
                attachmentsAsText: asText,
                supportsTools: !asText,
                active: [
                  row(1, SessionRole.user, [
                    const SessionTextPart('Typed text.\n\nSpoken words.'),
                    SessionAttachmentPart(
                      file: WorkspaceFileRef(
                        fileUuid: 'audio',
                        path: WorkspacePath.parse('/chat/speech.wav'),
                      ),
                      fileName: 'speech.wav',
                      mimeType: 'audio/wav',
                      sizeBytes: 1024,
                    ),
                  ]),
                ],
              );
          expect(
            messages.last.content,
            startsWith('Typed text.\n\nSpoken words.'),
          );
          expect(messages.last.audioFiles, isEmpty);
          expect(messages.last.content, contains('/chat/speech.wav'));
          if (!asText) {
            expect(messages.last.content, contains('transcribe_audio'));
          }
          expect(messages.last.content, isNot(contains('with read_file')));
        },
      );
    }
  }

  // A Claude model on OpenRouter refuses `input_audio` with a 400. Only the
  // helper transcription model gets the audio; the agent request carries the
  // transcript as text.
  test('a voice turn sends no audio bytes to a model without audio', () async {
    const claude = UnifiedModel(
      id: 'anthropic/claude-haiku-5.5',
      name: 'Claude Haiku',
      provider: ApiProviderType.openRouter,
      supportsTools: true,
    );
    final messages = await serializer.toChatMessages(
      systemPrompt: 'system',
      model: claude,
      attachmentsAsText: false,
      supportsTools: true,
      active: [
        row(1, SessionRole.user, [
          const SessionTextPart('Spoken words.'),
          SessionAttachmentPart(
            file: WorkspaceFileRef(
              fileUuid: 'voice',
              path: WorkspacePath.parse('/chat/attachments/voice_1.wav'),
            ),
            fileName: 'voice_1.wav',
            mimeType: 'audio/wav',
            sizeBytes: 80000,
          ),
        ]),
      ],
    );
    final request = buildStreamRequest(
      modelId: claude.id,
      messages: messages,
      tools: [
        {
          'type': 'function',
          'function': {
            'name': 'transcribe_audio',
            'parameters': {'type': 'object', 'properties': {}},
          },
        },
      ],
      promptCache: const PromptCacheDirectives(
        explicitBreakpoints: true,
        trailingMessageBreakpoints: 1,
      ),
    );
    expect(messages.expand((m) => m.audioFiles), isEmpty);
    final wire = jsonEncode(request);
    expect(wire, isNot(contains('input_audio')));
    expect(wire, contains('Spoken words.'));
  });

  test(
    'OpenRouter JSON merges users, canonicalizes calls, and repairs pairs',
    () async {
      final messages = await serializer.toChatMessages(
        systemPrompt: 'system',
        model: model,
        attachmentsAsText: false,
        supportsTools: true,
        active: [
          row(1, SessionRole.user, [const SessionTextPart('first')]),
          row(2, SessionRole.user, [const SessionTextPart('second'), image]),
          row(
            3,
            SessionRole.assistant,
            [const SessionTextPart('working')],
            calls: [
              const SessionToolCall(
                id: 'c1',
                name: 'read_file',
                argumentsJson: '{"z":1,"a":{"y":2,"x":3}}',
              ),
              const SessionToolCall(
                id: 'c2',
                name: 'read_file',
                argumentsJson: 'bad',
              ),
            ],
          ),
          row(
            4,
            SessionRole.tool,
            [const SessionTextPart('done')],
            callId: 'c1',
            toolName: 'read_file',
          ),
          row(5, SessionRole.assistant, [const SessionTextPart('answer')]),
          row(6, SessionRole.notice, [
            const SessionTextPart('hidden'),
          ], kind: SessionMessageKind.notice),
        ],
      );
      expect(messages.length, 6);
      expect(messages[1].toJson(), {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'first\n\nsecond'},
          {
            'type': 'image_url',
            'image_url': {'url': 'data:image/png;base64,YWJj'},
          },
        ],
      });
      expect(messages[2].toJson()['tool_calls'], [
        {
          'id': 'c1',
          'type': 'function',
          'function': {
            'name': 'read_file',
            'arguments': '{"a":{"x":3,"y":2},"z":1}',
          },
        },
        {
          'id': 'c2',
          'type': 'function',
          'function': {'name': 'read_file', 'arguments': '{}'},
        },
      ]);
      expect(messages[4].toJson(), {
        'role': 'tool',
        'content':
            '{"error":"result unavailable","outcome":"unknown","note":"Verify the current state before retrying this action."}',
        'tool_call_id': 'c2',
      });
      expect(messages.last.content, 'answer');
    },
  );

  test('vision fallback, missing image, attachments, and Codex shape', () async {
    final file = SessionAttachmentPart(
      file: WorkspaceFileRef(
        fileUuid: 'doc',
        path: WorkspacePath.parse('/chat/notes.pdf'),
      ),
      fileName: 'notes.pdf',
      mimeType: 'application/pdf',
      sizeBytes: 2048,
    );
    final messages = await serializer.toChatMessages(
      systemPrompt: 'system',
      model: plain,
      attachmentsAsText: false,
      supportsTools: true,
      active: [
        row(1, SessionRole.user, [image, missing, file]),
        row(
          2,
          SessionRole.assistant,
          const [],
          calls: [
            const SessionToolCall(
              id: 'c1',
              name: 'todo_list',
              argumentsJson: '{}',
            ),
          ],
        ),
        row(
          3,
          SessionRole.tool,
          [const SessionTextPart('ok')],
          callId: 'c1',
          toolName: 'todo_list',
        ),
      ],
    );
    expect(
      messages[1].content,
      contains('[image: /chat/picture.png — not visible to this model]'),
    );
    expect(
      messages[1].content,
      contains('[image: /chat/gone.png — not visible to this model]'),
    );
    expect(
      messages[1].content,
      contains(
        '[Attached file: /chat/notes.pdf (application/pdf, 2.0 KB) — read it with read_file]',
      ),
    );
    final visionMessages = await serializer.toChatMessages(
      systemPrompt: 'system',
      model: model,
      attachmentsAsText: false,
      supportsTools: true,
      active: [
        row(1, SessionRole.user, [missing]),
      ],
    );
    expect(visionMessages.last.content, '[image unavailable: /chat/gone.png]');
    expect(serializer.toResponsesInputForTest(messages), [
      {
        'role': 'user',
        'content': [
          {'type': 'input_text', 'text': messages[1].content},
        ],
      },
      {
        'type': 'function_call',
        'call_id': 'c1',
        'name': 'todo_list',
        'arguments': '{}',
      },
      {'type': 'function_call_output', 'call_id': 'c1', 'output': 'ok'},
    ]);
  });

  test(
    'selected non-tool model receives flattened history without replay authority',
    () async {
      final rows = [
        row(1, SessionRole.user, [image]),
        SessionMessage(
          id: 2,
          sessionId: 1,
          seq: 2,
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [SessionTextPart('Working')],
          toolCalls: const [
            SessionToolCall(
              id: 'call',
              name: 'read_file',
              argumentsJson: '{"path":"synthetic"}',
            ),
          ],
          providerReplay: {
            'provider': plain.provider.name,
            'modelId': plain.id,
            'opaque': 'synthetic',
          },
          active: true,
          createdAt: DateTime.utc(2026),
        ),
        row(
          3,
          SessionRole.tool,
          const [SessionTextPart('Retained result')],
          callId: 'call',
          toolName: 'read_file',
        ),
      ];
      final wire = await serializer.toChatMessages(
        systemPrompt: 'system',
        active: rows,
        model: plain,
        attachmentsAsText: true,
        supportsTools: false,
      );
      expect(wire.every((message) => message.role != 'tool'), isTrue);
      expect(
        wire.every(
          (message) => message.toolCalls == null && message.toolCallId == null,
        ),
        isTrue,
      );
      expect(wire.every((message) => message.providerReplay == null), isTrue);
      expect(wire.every((message) => message.images.isEmpty), isTrue);
      expect(
        wire.map((message) => message.content).join('\n'),
        contains('[Tool call: read_file]'),
      );
      expect(
        wire.map((message) => message.content).join('\n'),
        contains('[Tool result: read_file]'),
      );
      expect(
        wire.map((message) => message.content).join('\n'),
        contains('Retained result'),
      );
    },
  );

  Future<String> plainAttachment(_AttachmentText resolver) async {
    final file = SessionAttachmentPart(
      file: WorkspaceFileRef(
        fileUuid: 'doc',
        path: WorkspacePath.parse('/chat/notes.txt'),
      ),
      fileName: 'notes.txt',
      mimeType: 'text/plain',
      sizeBytes: 70000,
    );
    final wire = SessionWireSerializer(media: _Media(), attachments: resolver);
    final messages = await wire.toChatMessages(
      systemPrompt: 'system',
      model: plain,
      attachmentsAsText: true,
      supportsTools: true,
      active: [
        row(1, SessionRole.user, [file]),
      ],
    );
    return messages[1].content;
  }

  test('plain path inlines at most 60000 attachment characters', () async {
    expect(
      await plainAttachment(_AttachmentText()),
      '[Attached file: notes.txt]\n${'x' * 60000}\n'
      '[Attached file truncated: sent the first 60000 of 70000 characters of the extracted text; the rest was not sent.]',
    );
  });

  test('plain path cut never splits a surrogate pair', () async {
    final content = await plainAttachment(
      _AttachmentText('${'x' * 59999}😀${'y' * 100}'),
    );
    expect(
      content,
      '[Attached file: notes.txt]\n${'x' * 59999}\n'
      '[Attached file truncated: sent the first 59999 of 60101 characters of the extracted text; the rest was not sent.]',
    );
    final units = content.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final high = units[i] >= 0xD800 && units[i] <= 0xDBFF;
      final low = units[i] >= 0xDC00 && units[i] <= 0xDFFF;
      expect(high || low, isFalse, reason: 'unpaired surrogate at $i');
    }
  });

  test(
    'plain path ends a readable attachment with its extraction note',
    () async {
      expect(
        await plainAttachment(
          _AttachmentText('cells', 'Workbook extraction truncated.'),
        ),
        '[Attached file: notes.txt]\ncells\n'
        '[Attached file note: Workbook extraction truncated.]',
      );
    },
  );
}

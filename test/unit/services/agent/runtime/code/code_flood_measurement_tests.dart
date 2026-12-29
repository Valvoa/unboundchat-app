// SPDX-License-Identifier: MIT
part of 'code_rpc_bridge_test.dart';

class _FloodMedia implements SessionMediaResolver {
  _FloodMedia(this.encoded);
  final String encoded;
  @override
  Future<ImageAttachment?> image(SessionImagePart part) async =>
      ImageAttachment(base64Data: encoded, mimeType: 'image/png');
}

class _FloodGateway extends _Gateway {
  _FloodGateway(this.encoded);
  final String encoded;
  @override
  Future<KernelInvocationResult> invoke(
    KernelInvocationRequest request,
  ) async => KernelInvocationResult(
    kernelName: request.kernelName,
    result: AgentCapabilityResult.ok({
      'path': request.arguments['path'],
      'encoding': 'base64',
      'bytes': 150000,
      'content_base64': encoded,
    }),
    purity: AgentCapabilityPurity.pureRead,
    dispatched: true,
  );
}

// Executes the actual cell with a small local JS transport. Native WebView
// startup is outside this request-size test; RPC and serialization are real.
class _FloodSandbox implements AgentCodeRpcSandbox {
  _FloodSandbox({this.readDelay = Duration.zero});

  // Starting the reader late fills the child's stdout pipe, as a busy runner.
  final Duration readDelay;

  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      throw UnimplementedError();
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    const source = r'''
const readline=require('node:readline');
const pending=new Map(); let next=0; const logs=[];
readline.createInterface({input:process.stdin}).on('line',line=>{
  const m=JSON.parse(line); pending.get(m.id)(m.result); pending.delete(m.id);
});
const tools=new Proxy({}, {get:(_,tool)=>args=>new Promise(resolve=>{
  const id=++next; pending.set(id,resolve);
  process.stdout.write(JSON.stringify({id,tool,args})+'\n');
})});
(async()=>{
  await new Function('tools','print','return (async()=>{'+process.argv[1]+'})()')(
    tools, value=>logs.push(String(value)));
  // Exit only after the row is flushed; exiting earlier cuts it at the pipe.
  process.stdout.write(JSON.stringify({done:true,stdout:logs.join('\n')})+'\n',
    e=>{if(e)process.stderr.write(String(e));process.exit(e?1:0)});
})().catch(e=>{process.stderr.write(String(e));process.exit(1)});
''';
    final child = await Process.start('node', ['-e', source, request.code]);
    final stderr = child.stderr.transform(utf8.decoder).join();
    await Future<void>.delayed(readDelay);
    String? output;
    await for (final line
        in child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final message = jsonDecode(line) as Map;
      if (message['done'] == true) {
        output = message['stdout'] as String;
      } else {
        final data = await handler(
          message['tool'] as String,
          (message['args'] as Map).cast<String, Object?>(),
        );
        child.stdin.writeln(jsonEncode({'id': message['id'], 'result': data}));
      }
    }
    final exit = await child.exitCode;
    expect(exit, 0, reason: await stderr);
    return _ok(output!);
  }
}

void codeFloodMeasurementTests() {
  test(
    'short printed base64 from a binary RPC stays out of model text',
    () async {
      final encoded = base64Encode(List.generate(1024, (i) => i % 256));
      final bridge = CodeRpcBridgeImpl(
        _Sandbox((request, handler) async {
          final data = await handler('read_file', {
            'path': '/chat/flight.png',
            'encoding': 'base64',
          });
          expect(data['content_base64'], encoded);
          return _ok((data['content_base64'] as String).substring(0, 64));
        }),
        _Dispatcher(
          (_, _) => {'encoding': 'base64', 'content_base64': encoded},
        ),
        loadStdlib: () async => '',
      );
      final result = await bridge.run(
        turn: _Turn(
          _surface(['read_file']),
          AgentRunCancellationToken(runId: 1, syncId: 'short'),
        ),
        executeCodeCallId: 'short',
        code: 'print(part)',
      );
      final wire = jsonEncode(result.toToolData());
      expect(wire, isNot(contains(encoded.substring(0, 64))));
      expect(wire, contains('/chat/flight.png'));
    },
  );
  test('digests and paths printed after a binary read stay visible', () async {
    final encoded = base64Encode(List.generate(1024, (i) => i % 256));
    const digest =
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
    final bridge = CodeRpcBridgeImpl(
      _Sandbox((request, handler) async {
        final data = await handler('read_file', {
          'path': '/chat/bundled/flight.png',
          'encoding': 'base64',
        });
        final copied = (data['content_base64'] as String).substring(0, 64);
        return _ok('/chat/bundled/flight.png $digest $copied');
      }),
      _Dispatcher(
        (_, _) => {
          'path': '/chat/bundled/flight.png',
          'encoding': 'base64',
          'content_base64': encoded,
        },
      ),
      loadStdlib: () async => '',
    );
    final result = await bridge.run(
      turn: _Turn(
        _surface(['read_file']),
        AgentRunCancellationToken(runId: 1, syncId: 'digest'),
      ),
      executeCodeCallId: 'digest',
      code: 'print(summary)',
    );
    final stdout = result.toToolData()['stdout'] as String;
    expect(stdout, contains(digest));
    expect(stdout, contains('/chat/bundled/flight.png '));
    expect(stdout, isNot(contains(encoded.substring(0, 64))));
  });
  test('control-byte output is replaced by a source reference', () {
    final result = CodeRpcRunResult(
      stdout: '\u0000' * 1000,
      stdoutTruncated: false,
      toolCallsMade: 0,
      timedOut: false,
      cancelled: false,
      sourceReference: '/chat/binary.dat',
    ).toToolData();
    expect(result['stdout'], isNot(contains('\u0000')));
    expect(result['stdout'], contains('/chat/binary.dat'));
  });

  test('flood child finishes a final row larger than the pipe', () async {
    final result =
        await _FloodSandbox(
          readDelay: const Duration(milliseconds: 500),
        ).runWithRpc(
          CodeRunRequest(code: "print('a'.repeat(200000))"),
          (_, _) async => const {},
          clockPaused: () => false,
        );
    expect(result.stdout, 'a' * 200000);
  });

  test('flood replay measures each real wire row', () async {
    const code =
        "const r = await tools.read_file({path:'/chat/flight.png', encoding: 'base64'}); print(r.content_base64.slice(0,60000));";

    // Representative PNG bytes, not a real screenshot. No
    // pixel decoding occurs at this boundary; byte size and identity matter.
    final random = Random(170);
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==',
    );
    final encoded = base64Encode([
      ...png,
      ...List.generate(150000 - png.length, (_) => random.nextInt(256)),
    ]);
    final serializer = SessionWireSerializer(media: _FloodMedia(encoded));
    final token = AgentRunCancellationToken(runId: 1, syncId: 'flood');
    final now = DateTime.utc(2026);
    final session = AgentSessionRecord(
      id: 1,
      sessionUuid: 'flood',
      kind: AgentSessionKind.chat,
      compressionCount: 0,
      counters: const SessionNudgeCounters(),
      todos: const [],
      state: const {},
      createdAt: now,
      updatedAt: now,
    );
    final dispatcher = RuntimeToolDispatcherImpl(
      registry: _Registry(),
      gateway: _FloodGateway(encoded),
      store: _Store(session),
      files: _Files(),
    );
    final bridge = CodeRpcBridgeImpl(
      _FloodSandbox(),
      dispatcher,
      loadStdlib: () async => '',
    );
    final rows = <SessionMessage>[];
    final stages = <(String, int)>[];
    SessionImagePart image(String uuid) => SessionImagePart(
      file: WorkspaceFileRef(
        fileUuid: uuid,
        path: WorkspacePath.parse('/chat/$uuid.png'),
      ),
      mimeType: 'image/png',
    );
    void add(
      SessionRole role,
      List<SessionContentPart> content, {
      String? callId,
      String? tool,
      List<SessionToolCall> calls = const [],
      SessionDisplayMetadata display = const SessionDisplayMetadata(),
    }) => rows.add(
      SessionMessage(
        id: rows.length + 1,
        sessionId: 1,
        seq: rows.length + 1,
        role: role,
        kind: SessionMessageKind.normal,
        content: content,
        toolCalls: calls,
        toolCallId: callId,
        toolName: tool,
        active: true,
        turnRunId: 1,
        display: display,
        createdAt: DateTime.utc(2026),
      ),
    );
    void tool(
      String name,
      String content, {
      SessionImagePart? photo,
      SessionDisplayMetadata display = const SessionDisplayMetadata(),
    }) {
      final id = 'call${rows.length}';
      add(
        SessionRole.assistant,
        const [],
        calls: [
          SessionToolCall(
            id: id,
            name: name,
            argumentsJson: jsonEncode(switch (name) {
              'vision_analyze' => {
                'image_url': '/chat/flight.png',
                'question': 'Which aircraft?',
              },
              'ocr' => {'path': '/chat/flight.png'},
              'execute_code' => {'code': code},
              'web_extract' => {
                'urls': [
                  'https://example.test/a',
                  'https://example.test/b',
                  'https://example.test/c',
                  'https://example.test/d',
                ],
                'char_limit': 15000,
              },
              _ => <String, Object?>{},
            }),
          ),
        ],
      );
      add(
        SessionRole.tool,
        [SessionTextPart(content), ?photo],
        callId: id,
        tool: name,
        display: display,
      );
      stages.add((name, rows.length));
    }

    add(SessionRole.user, [
      const SessionTextPart('Which aircraft?'),
      image('flight'),
    ]);
    stages.add(('user', rows.length));
    for (var i = 0; i < 4; i++) {
      tool(
        'vision_analyze',
        '{"path":"/chat/flight.png"}',
        photo: image('copy$i'),
      );
      if (i == 1) tool('ocr', 'cockpit label\n' * 100);
    }
    final cell = await bridge.run(
      turn: _Turn(_surface(['read_file']), token, sessionRecord: session),
      executeCodeCallId: 'execute',
      code: code,
    );
    tool(
      'execute_code',
      jsonEncode(cell.toToolData()),
      display: SessionDisplayMetadata(
        rpcCalls: cell.rpcCalls,
        // Even large private display metadata must stay outside the wire.
        extra: {'not_model_text': encoded * 10},
      ),
    );
    tool(
      'web_extract',
      jsonEncode({
        'results': List.generate(
          4,
          (i) => i.isEven
              ? {'content': 'page text ' * 1500}
              : {'error': 'ApplicationError'},
        ),
      }),
    );
    final results = <List<ChatMessage>>[];
    for (final (stage, count) in stages) {
      final wire = await serializer.toChatMessages(
        systemPrompt: 'system',
        active: rows.take(count).toList(),
        model: const UnifiedModel(
          id: 'flood',
          name: 'Flood',
          provider: ApiProviderType.openRouter,
          supportsVision: true,
        ),
        attachmentsAsText: false,
        supportsTools: true,
      );
      results.add(wire);
      int argumentChars(ChatMessage row) =>
          (row.toolCalls ?? const <Map<String, dynamic>>[]).fold(
            0,
            (n, call) =>
                n + ((call['function'] as Map)['arguments'] as String).length,
          );
      final args = wire.fold(0, (n, row) => n + argumentChars(row));
      final requestChars = jsonEncode(
        wire.map((row) => row.toJson()).toList(),
      ).length;
      final text = wire.fold(0, (n, row) => n + row.content.length);
      final images = wire.expand((row) => row.images).toList();
      final bytes = images.fold(
        0,
        (n, image) => n + base64Decode(image.base64Data).length,
      );
      stdout.writeln(
        'FLOOD step=$stage rows=$count text=$text images=${images.length} imageBytes=$bytes argumentChars=$args requestJsonChars=$requestChars',
      );
      for (var i = 0; i < wire.length; i++) {
        final row = wire[i];
        stdout.writeln(
          'FLOOD_ROW step=$count row=$i role=${row.role} call=${row.toolCallId ?? "-"} text=${row.content.length} images=${row.images.length} argumentChars=${argumentChars(row)}',
        );
      }
    }
    expect(results.last.expand((row) => row.images), hasLength(1));
    expect(
      results.last.map((row) => row.content).join(),
      isNot(contains(encoded.substring(0, 512))),
    );
    expect(
      results.last
          .where((row) => row.role == 'tool')
          .every((row) => row.content.length <= 100000),
      isTrue,
    );
    expect(
      rows.where((row) => row.toolName == 'read_file'),
      isEmpty,
      reason: 'Nested RPC results are raw script data, never session rows.',
    );
  });

  test('code result includes JSON escape and error bytes in its hard cap', () {
    for (final data in [
      CodeRpcRunResult(
        stdout: '"\\' * 25000,
        stdoutTruncated: false,
        toolCallsMade: 0,
        timedOut: false,
        cancelled: false,
      ),
      CodeRpcRunResult(
        stdout: '',
        stdoutTruncated: false,
        toolCallsMade: 1,
        timedOut: false,
        cancelled: false,
        error: {'message': 'big error ' * 300000},
      ),
    ]) {
      expect(jsonEncode(data.toToolData()).length, lessThanOrEqualTo(100000));
    }
  });
  test('execute_code unbounded error cannot escape through wire', () async {
    final serializer = SessionWireSerializer(media: _FloodMedia('AQID'));
    final wire = await serializer.toChatMessages(
      systemPrompt: '',
      active: [
        SessionMessage(
          id: 1,
          sessionId: 1,
          seq: 1,
          role: SessionRole.assistant,
          kind: SessionMessageKind.normal,
          content: const [],
          active: true,
          toolCalls: const [
            SessionToolCall(id: 'c', name: 'execute_code', argumentsJson: '{}'),
          ],
          createdAt: DateTime.utc(2026),
        ),
        SessionMessage(
          id: 2,
          sessionId: 1,
          seq: 2,
          role: SessionRole.tool,
          kind: SessionMessageKind.normal,
          active: true,
          toolCallId: 'c',
          toolName: 'execute_code',
          content: [
            SessionTextPart(
              jsonEncode(
                CodeRpcRunResult(
                  stdout: '',
                  stdoutTruncated: false,
                  toolCallsMade: 1,
                  timedOut: false,
                  cancelled: false,
                  error: {'message': 'big error ' * 300000},
                ).toToolData(),
              ),
            ),
          ],
          createdAt: DateTime.utc(2026),
        ),
      ],
      model: const UnifiedModel(
        id: 't',
        name: 'T',
        provider: ApiProviderType.openRouter,
      ),
      attachmentsAsText: false,
      supportsTools: true,
    );
    expect(wire.last.content.length, lessThanOrEqualTo(100000));
  });
}

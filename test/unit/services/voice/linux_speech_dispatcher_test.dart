// SPDX-License-Identifier: MIT
@TestOn('linux')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:unboundchat/services/voice/linux_speech_dispatcher.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:mocktail/mocktail.dart';

void main() {
  late Directory runtime;
  late _FakeSpeechDispatcher daemon;
  final services = <LinuxSpeechDispatcher>[];

  test(
    'socket read errors log a code without speech or raw error text',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final service = LinuxSpeechDispatcher(
        runtimeDirectory: runtime.path,
        connector: (_) => LinuxSpeechSocketAttempt(
          socket: Future.value(_ErrorSocket()),
          cancel: () {},
        ),
        daemonSpawner: () async {},
      );
      services.add(service);
      await expectLater(
        service.initialize(),
        throwsA(isA<LinuxSpeechDispatcherException>()),
      );
      expectServiceFailureLog(
        failureLogs,
        event: 'model.speech_transport.degraded',
        source: 'linux_speech_dispatcher',
      );
    },
  );

  setUp(() async {
    services.clear();
    // Linux limits the complete Unix socket path to 107 bytes. A compact
    // fixture prefix keeps the real socket usable under deep worktree TMPDIRs.
    runtime = await Directory.systemTemp.createTemp('sd_');
    daemon = _FakeSpeechDispatcher(runtime.path);
    await daemon.start();
  });

  tearDown(() async {
    for (final service in services) {
      await service.dispose();
    }
    await daemon.close();
    if (await runtime.exists()) await runtime.delete(recursive: true);
  });

  LinuxSpeechDispatcher create({
    void Function()? onStart,
    void Function()? onCompletion,
    void Function()? onCancel,
    void Function(LinuxSpeechDispatcherException)? onError,
    Duration commandTimeout = const Duration(milliseconds: 250),
    int maxQueuedCommands = 64,
  }) {
    final service = LinuxSpeechDispatcher(
      runtimeDirectory: runtime.path,
      daemonSpawner: () async {},
      commandTimeout: commandTimeout,
      connectTimeout: const Duration(milliseconds: 250),
      maxQueuedCommands: maxQueuedCommands,
      onStart: onStart,
      onCompletion: onCompletion,
      onCancel: onCancel,
      onError: onError,
    );
    services.add(service);
    return service;
  }

  test('initializes safe local settings and maps message events', () async {
    var starts = 0;
    var completions = 0;
    final service = create(
      onStart: () => starts++,
      onCompletion: () => completions++,
    );

    await service.initialize();
    expect(daemon.commands.take(11), [
      'SET SELF CLIENT_NAME local:unboundchat:readaloud',
      'SET SELF OUTPUT_MODULE espeak-ng',
      'SET SELF SSML_MODE off',
      'SET SELF NOTIFICATION BEGIN on',
      'SET SELF NOTIFICATION END on',
      'SET SELF NOTIFICATION CANCEL on',
      'SET SELF NOTIFICATION PAUSE on',
      'SET SELF NOTIFICATION RESUME on',
      'SET SELF RATE 0',
      'SET SELF PITCH 0',
      'SET SELF VOLUME 100',
    ]);
    expect(daemon.commands, contains('SET SELF LANGUAGE en-US'));
    expect(daemon.commands, everyElement(isNot(contains('HISTORY'))));
    expect(daemon.commands, everyElement(isNot(contains(' ALL'))));

    await service.speak('hello');
    daemon.notify(701, 1);
    await _eventsRun();
    daemon.notify(702, 1);
    await _eventsRun();

    expect(starts, 1);
    expect(completions, 1);
  });

  test('discovers languages and real voice names with variants', () async {
    final service = create();

    final voices = await service.getVoices();
    final languages = await service.getLanguages();
    await service.setVoice('English (America)', 'en-US');
    await service.setVoice('English (America)+Adam', 'en-US');

    expect(
      voices,
      containsAll([
        const LinuxSpeechVoice(name: 'English (America)', locale: 'en-US'),
        const LinuxSpeechVoice(name: 'English (America)+Adam', locale: 'en-US'),
      ]),
    );
    expect(languages, ['de-DE', 'en-US']);
    expect(
      daemon.commands,
      containsAll([
        'SET SELF SYNTHESIS_VOICE English (America)',
        'SET SELF SYNTHESIS_VOICE English (America)+Adam',
      ]),
    );
    expect(
      daemon.commands.where((value) => value == 'LIST SYNTHESIS_VOICES'),
      hasLength(1),
    );
  });

  test('full Ubuntu voice catalog fits the bounded parser', () async {
    daemon.largeCatalog = true;
    final service = create(commandTimeout: const Duration(seconds: 3));
    expect(await service.getVoices(), hasLength(13362));
    await service.setVoice('Voice1', 'en-GB-X-RP');
  });

  test('same-chunk completion is retained and clears queued speech', () async {
    daemon.completeImmediately = true;
    var completed = 0;
    final service = create(onCompletion: () => completed++);
    await service.speak('Short');
    expect(completed, 1);
    expect(service.isSpeaking, isFalse);
  });

  test(
    'stop after pause also clears daemon pause before a new utterance',
    () async {
      final service = create();
      await service.speak('Old');
      await service.pause();
      await service.stop();
      await service.speak('New');
      expect(
        daemon.commands,
        containsAllInOrder([
          'PAUSE SELF',
          'CANCEL SELF',
          'RESUME SELF',
          'SPEAK',
        ]),
      );
      expect(service.isSpeaking, isTrue);
    },
  );

  test('dot-stuffs normalized UTF-8 data without making commands', () async {
    final service = create();
    const text = 'first\rSET SELF VOLUME -100\r\n.\nümlaut';

    await service.speak(text);

    expect(daemon.lastBodyLines, [
      'first',
      'SET SELF VOLUME -100',
      '..',
      'ümlaut',
    ]);
    expect(
      daemon.commands.where((command) => command.contains('VOLUME -100')),
      isEmpty,
    );
  });

  test(
    'rejects injected names, bad tags, huge text, and non-finite values',
    () async {
      final errors = <LinuxSpeechDispatcherException>[];
      final service = create(onError: errors.add);
      await service.initialize();

      await expectLater(
        service.setLanguage('en-US\r\nCANCEL ALL'),
        _failsWith(LinuxSpeechDispatcherErrorCode.invalidArgument),
      );
      await expectLater(
        service.setVoice('English (America)\nQUIT', 'en-US'),
        _failsWith(LinuxSpeechDispatcherErrorCode.invalidArgument),
      );
      await expectLater(
        service.setVoice('Not Enumerated', 'en-US'),
        _failsWith(LinuxSpeechDispatcherErrorCode.invalidArgument),
      );
      await expectLater(
        service.setSpeechRate(double.nan),
        _failsWith(LinuxSpeechDispatcherErrorCode.invalidArgument),
      );
      await expectLater(
        service.speak('x' * (1024 * 1024 + 1)),
        _failsWith(LinuxSpeechDispatcherErrorCode.textTooLarge),
      );

      expect(errors, isNotEmpty);
      expect(daemon.commands, isNot(contains('CANCEL ALL')));
    },
  );

  test('clamps numbers and keeps documented neutral values', () async {
    final service = create();

    await service.setSpeechRate(.5);
    await service.setSpeechRate(9);
    await service.setPitch(1);
    await service.setPitch(-2);
    await service.setVolume(1);
    await service.setVolume(-2);

    expect(
      daemon.commands,
      containsAll([
        'SET SELF RATE 0',
        'SET SELF RATE 100',
        'SET SELF PITCH 0',
        'SET SELF PITCH -100',
        'SET SELF VOLUME 100',
        'SET SELF VOLUME -100',
      ]),
    );
  });

  test('stale end and cancel events cannot clear a newer utterance', () async {
    var starts = 0;
    var completions = 0;
    var cancels = 0;
    final service = create(
      onStart: () => starts++,
      onCompletion: () => completions++,
      onCancel: () => cancels++,
    );

    await service.speak('old');
    await service.speak('new');
    daemon.notify(701, 2);
    daemon.notify(702, 1);
    daemon.notify(703, 1);
    await _eventsRun();
    expect(starts, 1);
    expect(completions, 0);

    daemon.notify(702, 2);
    await _eventsRun();
    expect(completions, 1);
    expect(cancels, 1);
  });

  test('pause clears callback state and a new speak resumes SELF', () async {
    var cancels = 0;
    final service = create(onCancel: () => cancels++);

    await service.speak('old');
    daemon.notify(701, 1);
    await _eventsRun();
    await service.pause();
    await service.speak('new');

    expect(cancels, 1);
    expect(
      daemon.commands,
      containsAllInOrder(['PAUSE SELF', 'CANCEL SELF', 'RESUME SELF', 'SPEAK']),
    );
    expect(daemon.commands, isNot(contains('PAUSE ALL')));
  });

  test('timeout closes the socket and the next call reconnects', () async {
    final errors = <LinuxSpeechDispatcherException>[];
    final service = create(
      commandTimeout: const Duration(milliseconds: 40),
      onError: errors.add,
    );
    await service.initialize();
    daemon.silenceNext = true;

    await expectLater(
      service.setLanguage('de-DE'),
      _failsWith(LinuxSpeechDispatcherErrorCode.timedOut),
    );
    await service.setLanguage('fr-FR');

    expect(daemon.connectionCount, 2);
    expect(
      errors.map((error) => error.code),
      contains(LinuxSpeechDispatcherErrorCode.timedOut),
    );
  });

  test(
    'stop, queued speak, and dispose finish without a socket leak',
    () async {
      final service = create(commandTimeout: const Duration(milliseconds: 40));
      await service.speak('active');
      daemon.silenceNext = true;

      final stopping = service.stop();
      await _eventsRun();
      final queuedSpeak = service.speak('queued');
      final disposing = service.dispose();
      final stoppingCheck = expectLater(
        stopping,
        _failsWith(LinuxSpeechDispatcherErrorCode.timedOut),
      );
      final queuedCheck = expectLater(
        queuedSpeak,
        _failsWith(LinuxSpeechDispatcherErrorCode.disposed),
      );

      await stoppingCheck;
      await queuedCheck;
      await disposing;
      await expectLater(
        service.speak('after dispose'),
        _failsWith(LinuxSpeechDispatcherErrorCode.disposed),
      );
    },
  );

  test('malformed and rejected replies expose only safe error codes', () async {
    final service = create();
    await service.initialize();
    daemon.rawNext = List<int>.filled(64 * 1024 + 1, 65);

    await expectLater(
      service.setLanguage('de-DE'),
      _failsWith(LinuxSpeechDispatcherErrorCode.malformedReply),
    );
    daemon.rawNext = utf8.encode('not an SSIP reply with private detail\r\n');

    Object? malformed;
    try {
      await service.setLanguage('fr-FR');
    } on Object catch (error) {
      malformed = error;
    }
    expect(malformed, isA<LinuxSpeechDispatcherException>());
    expect(malformed.toString(), isNot(contains('private detail')));

    daemon.rejectNext = true;
    await expectLater(
      service.setLanguage('it-IT'),
      _failsWith(LinuxSpeechDispatcherErrorCode.commandRejected),
    );
  });

  test('only one queued command is admitted when the bound is full', () async {
    final service = create(
      commandTimeout: const Duration(milliseconds: 80),
      maxQueuedCommands: 1,
    );
    await service.initialize();
    daemon.silenceNext = true;

    final first = service.setLanguage('de-DE');
    await _eventsRun();
    await expectLater(
      service.setLanguage('fr-FR'),
      _failsWith(LinuxSpeechDispatcherErrorCode.queueFull),
    );
    await expectLater(
      first,
      _failsWith(LinuxSpeechDispatcherErrorCode.timedOut),
    );
  });

  test(
    'dispose cancels an in-flight connection setup and waits for it',
    () async {
      final socket = Completer<Socket>();
      var cancelled = false;
      final service = LinuxSpeechDispatcher(
        runtimeDirectory: runtime.path,
        connector: (_) => LinuxSpeechSocketAttempt(
          socket: socket.future,
          cancel: () {
            cancelled = true;
            if (!socket.isCompleted) {
              socket.completeError(const SocketException('cancelled'));
            }
          },
        ),
        daemonSpawner: () async {},
        connectTimeout: const Duration(milliseconds: 100),
      );
      services.add(service);

      final initializing = service.initialize();
      final initializingCheck = expectLater(
        initializing,
        throwsA(isA<LinuxSpeechDispatcherException>()),
      );
      await _eventsRun();
      await service.dispose();

      expect(cancelled, isTrue);
      await initializingCheck;
      await expectLater(
        service.speak('never sent'),
        _failsWith(LinuxSpeechDispatcherErrorCode.disposed),
      );
    },
  );

  test(
    'initial local connect failure spawns once and retries Unix socket',
    () async {
      await daemon.close();
      var spawns = 0;
      final service = LinuxSpeechDispatcher(
        runtimeDirectory: runtime.path,
        connectTimeout: const Duration(milliseconds: 250),
        daemonSpawner: () async {
          spawns++;
          daemon = _FakeSpeechDispatcher(runtime.path);
          await daemon.start();
        },
      );
      services.add(service);

      await service.initialize();
      await service.initialize();

      expect(spawns, 1);
      expect(daemon.connectionCount, 1);
    },
  );
}

Matcher _failsWith(LinuxSpeechDispatcherErrorCode code) => throwsA(
  isA<LinuxSpeechDispatcherException>().having(
    (error) => error.code,
    'code',
    code,
  ),
);

Future<void> _eventsRun() =>
    Future<void>.delayed(const Duration(milliseconds: 10));

final class _FakeSpeechDispatcher {
  _FakeSpeechDispatcher(this.runtimeDirectory);

  final String runtimeDirectory;
  final commands = <String>[];
  final lastBodyLines = <String>[];
  final _clients = <_FakeClient>[];
  ServerSocket? _server;
  StreamSubscription<Socket>? _serverSubscription;
  var connectionCount = 0;
  var nextMessageId = 1;
  var completeImmediately = false;
  var largeCatalog = false;
  var silenceNext = false;
  var rejectNext = false;
  List<int>? rawNext;

  String get socketPath => '$runtimeDirectory/speech-dispatcher/speechd.sock';

  Future<void> start() async {
    await Directory(
      '$runtimeDirectory/speech-dispatcher',
    ).create(recursive: true);
    _server = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    _serverSubscription = _server!.listen(_accept);
  }

  void _accept(Socket socket) {
    connectionCount++;
    final client = _FakeClient(socket, _handleLine);
    _clients.add(client);
    client.start();
  }

  void _handleLine(_FakeClient client, String line) {
    if (client.receivingBody) {
      if (line == '.') {
        client.receivingBody = false;
        final id = nextMessageId++;
        client.reply(
          '225-$id\r\n225 OK MESSAGE QUEUED\r\n'
          '${completeImmediately ? '701-$id\r\n701-1\r\n701 BEGIN\r\n702-$id\r\n702-1\r\n702 END\r\n' : ''}',
        );
      } else {
        lastBodyLines.add(line);
      }
      return;
    }

    commands.add(line);
    if (silenceNext) {
      silenceNext = false;
      return;
    }
    if (rawNext case final raw?) {
      rawNext = null;
      client.socket.add(raw);
      return;
    }
    if (rejectNext) {
      rejectNext = false;
      client.reply('500 private daemon detail\r\n');
      return;
    }
    if (line == 'SPEAK') {
      lastBodyLines.clear();
      client.receivingBody = true;
      client.reply('230 OK RECEIVING DATA\r\n');
    } else if (line == 'LIST SYNTHESIS_VOICES') {
      if (largeCatalog) {
        client.reply(
          '${List.generate(13362, (i) => '249-Voice$i\ten-GB-X-RP\tnone\r\n').join()}249 OK VOICE LIST SENT\r\n',
        );
        return;
      }
      client.reply(
        '249-English (America)\ten-US\tnone\r\n'
        '249-English (America)+Adam\ten-US\tAdam\r\n'
        '249-German\tde-DE\tnone\r\n'
        '249 OK VOICE LIST SENT\r\n',
      );
    } else if (line.startsWith('SET SELF CLIENT_NAME ')) {
      client.reply('208 OK CLIENT NAME SET\r\n');
    } else if (line == 'SET SELF OUTPUT_MODULE espeak-ng') {
      client.reply('216 OK OUTPUT MODULE SET\r\n');
    } else {
      client.reply('200 OK\r\n');
    }
  }

  void notify(int code, int messageId) {
    final client = _clients.lastWhere((value) => !value.closed);
    final label = switch (code) {
      701 => 'BEGIN',
      702 => 'END',
      703 => 'CANCELED',
      704 => 'PAUSED',
      705 => 'RESUMED',
      _ => 'EVENT',
    };
    client.reply('$code-$messageId\r\n$code-1\r\n$code $label\r\n');
  }

  Future<void> close() async {
    await _serverSubscription?.cancel();
    await _server?.close();
    for (final client in _clients) {
      await client.close();
    }
    _clients.clear();
    _server = null;
    final file = File(socketPath);
    if (await file.exists()) await file.delete();
  }
}

final class _FakeClient {
  _FakeClient(this.socket, this.onLine);

  final Socket socket;
  final void Function(_FakeClient client, String line) onLine;
  final _input = <int>[];
  StreamSubscription<List<int>>? _subscription;
  var receivingBody = false;
  var closed = false;

  void start() {
    _subscription = socket.listen(
      _read,
      onDone: () => closed = true,
      onError: (_) => closed = true,
    );
  }

  void _read(List<int> bytes) {
    _input.addAll(bytes);
    while (true) {
      final newline = _input.indexOf(10);
      if (newline < 0) return;
      final lineBytes = _input.sublist(0, newline);
      _input.removeRange(0, newline + 1);
      if (lineBytes.isNotEmpty && lineBytes.last == 13) lineBytes.removeLast();
      onLine(this, utf8.decode(lineBytes));
    }
  }

  void reply(String value) => socket.add(utf8.encode(value));

  Future<void> close() async {
    if (!closed) {
      closed = true;
      socket.destroy();
    }
    await _subscription?.cancel();
  }
}

class _ErrorSocket extends Fake implements Socket {
  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream<Uint8List>.error(StateError('private-failure-content')).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  void add(List<int> data) {}
  @override
  Future<void> flush() async {}
  @override
  void destroy() {}
}

// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

part 'linux_speech_dispatcher_protocol.dart';

/// Local Linux text-to-speech over Speech Dispatcher's Unix SSIP socket.
final class LinuxSpeechDispatcher {
  /// Creates a local-only Speech Dispatcher client.
  LinuxSpeechDispatcher({
    LinuxSpeechSocketConnector? connector,
    LinuxSpeechDaemonSpawner? daemonSpawner,
    this.onStart,
    this.onCompletion,
    this.onCancel,
    this.onError,
    String? runtimeDirectory,
    Duration connectTimeout = const Duration(seconds: 2),
    Duration commandTimeout = const Duration(seconds: 4),
    int maxQueuedCommands = 64,
  }) : _connector = connector ?? _linuxSpeechDefaultConnector,
       _daemonSpawner = daemonSpawner ?? _linuxSpeechDefaultDaemonSpawner,
       _runtimeDirectory = runtimeDirectory,
       _connectTimeout = connectTimeout,
       _commandTimeout = commandTimeout,
       _maxQueuedCommands = maxQueuedCommands;

  final LinuxSpeechSocketConnector _connector;
  final LinuxSpeechDaemonSpawner _daemonSpawner;
  final void Function()? onStart;
  final void Function()? onCompletion;
  final void Function()? onCancel;
  final void Function(LinuxSpeechDispatcherException error)? onError;
  final String? _runtimeDirectory;
  final Duration _connectTimeout;
  final Duration _commandTimeout;
  final int _maxQueuedCommands;

  Socket? _socket;
  StreamSubscription<List<int>>? _socketSubscription;
  LinuxSpeechSocketAttempt? _connectionAttempt;
  _SsipReplyParser? _parser;
  Completer<_SsipReply>? _pendingReply;
  Future<void>? _initializing;
  Future<void>? _disposing;
  Future<void> _queueTail = Future<void>.value();
  List<LinuxSpeechVoice>? _voices;
  String? _currentMessageId;
  var _socketGeneration = 0;
  var _queuedCommands = 0;
  var _initialized = false;
  var _disposed = false;
  var _spawnAttempted = false;
  var _awaitingSpeechId = false;
  var _paused = false;
  var _cancelCallbackSent = false;

  /// Whether this connection has queued or playing, unpaused speech.
  bool get isSpeaking => _currentMessageId != null && !_paused;

  /// Opens the Unix socket and applies safe offline defaults.
  Future<void> initialize() {
    if (_disposed) {
      return Future.error(_error(LinuxSpeechDispatcherErrorCode.disposed));
    }
    if (_initialized) return Future<void>.value();
    return _initializing ??= _initializeOnce();
  }

  Future<void> _initializeOnce() async {
    try {
      await _openAndConfigure();
    } on LinuxSpeechDispatcherException catch (error) {
      if (!error._wasReported &&
          error.code != LinuxSpeechDispatcherErrorCode.disposed) {
        onError?.call(error);
      }
      rethrow;
    } finally {
      _initializing = null;
    }
  }

  Future<void> _openAndConfigure() async {
    final socketPath = _socketPath();
    try {
      await _connect(socketPath);
      // A failed spawn/reconnect is returned to initialize and its error callback.
    } on LinuxSpeechDispatcherException {
      if (_disposed || _spawnAttempted) rethrow;
      _spawnAttempted = true;
      try {
        await _daemonSpawner().timeout(
          _connectTimeout + const Duration(seconds: 3),
        );
        // The typed daemonUnavailable failure is sent through onError below.
      } on Object {
        throw _reported(LinuxSpeechDispatcherErrorCode.daemonUnavailable);
      }
      await _connect(socketPath);
    }

    try {
      await _expectOk('SET SELF CLIENT_NAME local:unboundchat:readaloud');
      await _expectOk('SET SELF OUTPUT_MODULE espeak-ng');
      await _expectOk('SET SELF SSML_MODE off');
      for (final event in const ['BEGIN', 'END', 'CANCEL', 'PAUSE', 'RESUME']) {
        await _expectOk('SET SELF NOTIFICATION $event on');
      }
      await _expectOk('SET SELF RATE 0');
      await _expectOk('SET SELF PITCH 0');
      await _expectOk('SET SELF VOLUME 100');
      await _expectOk('SET SELF LANGUAGE en-US');
      if (_disposed) throw _error(LinuxSpeechDispatcherErrorCode.disposed);
      _initialized = true;
      // Initialization failure is rethrown and reported by initialize.
    } on Object {
      await _closeSocket();
      rethrow;
    }
  }

  /// Returns the unique locales advertised by the current voice catalog.
  Future<List<String>> getLanguages() => _schedule(() async {
    await initialize();
    final voices = await _loadVoices();
    final languages = voices.map((voice) => voice.locale).toSet().toList()
      ..sort();
    return languages;
  });

  /// Returns the real eSpeak NG voices advertised by Speech Dispatcher.
  Future<List<LinuxSpeechVoice>> getVoices() => _schedule(() async {
    await initialize();
    return List.unmodifiable(await _loadVoices());
  });

  /// Sets a validated language tag.
  Future<void> setLanguage(String language) async {
    _validateLanguage(language);
    await _schedule(() async {
      await initialize();
      await _expectOk('SET SELF LANGUAGE $language');
    });
  }

  /// Selects a real voice that was present in the last fetched catalog.
  Future<void> setVoice(String name, String locale) async {
    _validateLanguage(locale);
    _validateCommandValue(name);
    await _schedule(() async {
      await initialize();
      final catalog = await _loadVoices();
      if (!catalog.contains(LinuxSpeechVoice(name: name, locale: locale))) {
        throw _reported(LinuxSpeechDispatcherErrorCode.invalidArgument);
      }
      await _expectOk('SET SELF LANGUAGE $locale');
      await _expectOk('SET SELF SYNTHESIS_VOICE $name');
    });
  }

  /// Sets speech speed. Values outside 0–1 are clamped.
  Future<void> setSpeechRate(double rate) async {
    final value = _clampFinite(rate, 0, 1);
    await _setNumber('RATE', (value * 200 - 100).round());
  }

  /// Sets pitch. Values outside 0.5–2 are clamped.
  Future<void> setPitch(double pitch) async {
    final value = _clampFinite(pitch, .5, 2);
    final mapped = value <= 1 ? ((value - 1) * 200) : ((value - 1) * 100);
    await _setNumber('PITCH', mapped.round());
  }

  /// Sets volume. Values outside 0–1 are clamped.
  Future<void> setVolume(double volume) async {
    final value = _clampFinite(volume, 0, 1);
    await _setNumber('VOLUME', (value * 200 - 100).round());
  }

  Future<void> _setNumber(String setting, int value) => _schedule(() async {
    await initialize();
    await _expectOk('SET SELF $setting $value');
  });

  /// Queues plain UTF-8 text after canceling this client's older speech.
  Future<void> speak(String text) async {
    if (text.isEmpty) return;
    final body = _encodeSpeech(text);
    await _schedule(() async {
      await initialize();
      final wasPaused = _paused;
      await _expectOk('CANCEL SELF');
      _clearCurrent(cancel: true);
      if (wasPaused) {
        await _expectOk('RESUME SELF');
        _paused = false;
      }
      final ready = await _command('SPEAK');
      if (ready.code != 230) {
        throw _reported(LinuxSpeechDispatcherErrorCode.commandRejected);
      }
      _awaitingSpeechId = true;
      final _SsipReply queued;
      try {
        queued = await _data(body);
      } finally {
        _awaitingSpeechId = false;
      }
      if (queued.code != 225 ||
          queued.data.isEmpty ||
          !_isId(queued.data.first)) {
        throw _reported(LinuxSpeechDispatcherErrorCode.malformedReply);
      }
    });
  }

  /// Cancels only speech owned by this client.
  Future<void> stop() => _schedule(() async {
    if (!_initialized || _socket == null) return;
    final wasPaused = _paused;
    await _expectOk('CANCEL SELF');
    _clearCurrent(cancel: true);
    if (wasPaused) await _expectOk('RESUME SELF');
  });

  /// Pauses this client and maps the stopped-audio state to [onCancel].
  Future<void> pause() => _schedule(() async {
    if (!_initialized || _socket == null) return;
    await _expectOk('PAUSE SELF');
    _paused = true;
    if (_currentMessageId != null && !_cancelCallbackSent) {
      _cancelCallbackSent = true;
      onCancel?.call();
    }
  });

  /// Cancels this client's speech and closes its socket.
  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _connectionAttempt?.cancel();
    final initializing = _initializing;
    if (initializing != null) {
      try {
        await initializing;
        // log-hygiene: ignore The initialization caller and onError receive the typed failure.
      } on Object {
        // The caller that started initialization receives its typed failure.
      }
    }
    await _queueTail;
    try {
      if (_socket != null) await _expectOk('CANCEL SELF');
      // log-hygiene: ignore _expectOk reports the cancel failure through onError.
    } on Object {
      // Closing the private connection is still required after cancel failure.
    } finally {
      _clearCurrent(cancel: true);
      await _closeSocket();
    }
  }

  Future<List<LinuxSpeechVoice>> _loadVoices() async {
    if (_voices case final voices?) return voices;
    final reply = await _command('LIST SYNTHESIS_VOICES');
    if (reply.code != 249) {
      throw _reported(LinuxSpeechDispatcherErrorCode.commandRejected);
    }
    final result = <LinuxSpeechVoice>{};
    for (final row in reply.data) {
      final fields = row.split('\t');
      if (fields.length != 3 || fields[0].isEmpty) {
        await _failMalformedCatalog();
      }
      final name = fields[0];
      if (!_isLanguage(fields[1]) || !_isSafeCommandValue(name)) {
        await _failMalformedCatalog();
      }
      final voice = LinuxSpeechVoice(name: name, locale: fields[1]);
      result.add(voice);
    }
    return _voices = List.unmodifiable(result);
  }

  Future<Never> _failMalformedCatalog() async {
    final error = _reported(LinuxSpeechDispatcherErrorCode.malformedReply);
    await _breakConnection(error);
    throw error;
  }

  Future<T> _schedule<T>(Future<T> Function() action) {
    if (_disposed) {
      return Future.error(_error(LinuxSpeechDispatcherErrorCode.disposed));
    }
    if (_queuedCommands >= _maxQueuedCommands) {
      return Future.error(_reported(LinuxSpeechDispatcherErrorCode.queueFull));
    }
    _queuedCommands++;
    final result = Completer<T>();
    final previous = _queueTail;
    _queueTail = () async {
      try {
        await previous;
        if (_disposed) throw _error(LinuxSpeechDispatcherErrorCode.disposed);
        result.complete(await action());
        // log-hygiene: ignore The operation completer below returns the failure to its caller.
      } on Object catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      } finally {
        _queuedCommands--;
      }
    }();
    return result.future;
  }

  Future<void> _connect(String socketPath) async {
    LinuxSpeechSocketAttempt attempt;
    try {
      attempt = _connector(socketPath);
      _connectionAttempt = attempt;
      final socket = await attempt.socket.timeout(
        _connectTimeout,
        onTimeout: () {
          attempt.cancel();
          throw _error(LinuxSpeechDispatcherErrorCode.timedOut);
        },
      );
      if (_disposed) {
        socket.destroy();
        throw _error(LinuxSpeechDispatcherErrorCode.disposed);
      }
      _attach(socket);
    } on LinuxSpeechDispatcherException {
      rethrow;
      // The safe connection failure is reported by initialize.
    } on Object {
      throw _error(LinuxSpeechDispatcherErrorCode.connectionFailed);
    } finally {
      _connectionAttempt = null;
    }
  }

  void _attach(Socket socket) {
    final generation = ++_socketGeneration;
    _socket = socket;
    _parser = _SsipReplyParser(
      onReply: (reply) => _handleReply(generation, reply),
      onMalformed: () => _handleMalformed(generation),
    );
    _socketSubscription = socket.listen(
      (bytes) => _parser?.add(bytes),
      onError: (error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.modelSpeechTransportTimedOut
              : LogEvents.modelSpeechTransportDegraded,
          fields: asyncFailureFields(
            error,
            source: 'linux_speech_dispatcher',
            operation: 'attach',
            category: 'model',
          ),
        );
        return _handleConnectionLoss(generation);
      },
      onDone: () => _handleConnectionLoss(generation),
      cancelOnError: true,
    );
  }

  void _handleReply(int generation, _SsipReply reply) {
    if (generation != _socketGeneration) return;
    if (reply.code >= 700 && reply.code <= 799) {
      _notification(reply);
      return;
    }
    final pending = _pendingReply;
    if (pending == null || pending.isCompleted) {
      _handleMalformed(generation);
      return;
    }
    // Set ownership before parsing notifications in the same socket chunk.
    if (_awaitingSpeechId &&
        reply.code == 225 &&
        reply.data.isNotEmpty &&
        _isId(reply.data.first)) {
      _currentMessageId = reply.data.first;
      _cancelCallbackSent = false;
    }
    pending.complete(reply);
  }

  void _handleMalformed(int generation) {
    if (generation != _socketGeneration) return;
    final error = _reported(LinuxSpeechDispatcherErrorCode.malformedReply);
    unawaited(_breakConnection(error));
  }

  void _handleConnectionLoss(int generation) {
    if (generation != _socketGeneration || _disposed) return;
    final error = _reported(LinuxSpeechDispatcherErrorCode.connectionLost);
    unawaited(_breakConnection(error));
  }

  Future<_SsipReply> _command(String command) =>
      _writeAndWait(utf8.encode('$command\r\n'));

  Future<_SsipReply> _data(List<int> body) => _writeAndWait(body);

  Future<_SsipReply> _writeAndWait(List<int> bytes) async {
    final socket = _socket;
    if (socket == null || _pendingReply != null) {
      throw _reported(LinuxSpeechDispatcherErrorCode.connectionLost);
    }
    final pending = Completer<_SsipReply>();
    _pendingReply = pending;
    try {
      socket.add(bytes);
      final results = await Future.wait<Object?>([
        socket.flush().timeout(_commandTimeout),
        pending.future.timeout(_commandTimeout),
      ]);
      return results.last! as _SsipReply;
    } on TimeoutException {
      final error = _reported(LinuxSpeechDispatcherErrorCode.timedOut);
      await _breakConnection(error);
      throw error;
    } on LinuxSpeechDispatcherException {
      rethrow;
      // _reported invokes onError and the typed failure is rethrown.
    } on Object {
      final error = _reported(LinuxSpeechDispatcherErrorCode.connectionLost);
      await _breakConnection(error);
      throw error;
    } finally {
      if (identical(_pendingReply, pending)) _pendingReply = null;
    }
  }

  Future<void> _expectOk(String command) async {
    final reply = await _command(command);
    if (reply.code < 200 || reply.code >= 300) {
      throw _reported(LinuxSpeechDispatcherErrorCode.commandRejected);
    }
  }

  Future<void> _breakConnection(LinuxSpeechDispatcherException error) async {
    final pending = _pendingReply;
    _pendingReply = null;
    if (pending != null && !pending.isCompleted) pending.completeError(error);
    _initialized = false;
    _spawnAttempted = false;
    _voices = null;
    _clearCurrent(cancel: true);
    await _closeSocket();
  }

  Future<void> _closeSocket() async {
    final socket = _socket;
    final subscription = _socketSubscription;
    _socket = null;
    _socketSubscription = null;
    _parser = null;
    _initialized = false;
    _voices = null;
    _paused = false;
    _socketGeneration++;
    socket?.destroy();
    await subscription?.cancel();
  }

  void _clearCurrent({required bool cancel}) {
    final hadMessage = _currentMessageId != null;
    _currentMessageId = null;
    _paused = false;
    if (cancel && hadMessage && !_cancelCallbackSent) onCancel?.call();
    _cancelCallbackSent = false;
  }
}

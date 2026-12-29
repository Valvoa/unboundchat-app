// SPDX-License-Identifier: MIT
part of 'linux_speech_dispatcher.dart';

const _linuxSpeechMaxTextBytes = 1024 * 1024;
final _linuxSpeechLanguageTag = RegExp(
  r'^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$',
);

typedef LinuxSpeechDaemonSpawner = Future<void> Function();
typedef LinuxSpeechSocketConnector =
    LinuxSpeechSocketAttempt Function(String socketPath);

/// A socket attempt that can be stopped while the operating system connects.
final class LinuxSpeechSocketAttempt {
  const LinuxSpeechSocketAttempt({required this.socket, required this.cancel});

  final Future<Socket> socket;
  final void Function() cancel;
}

enum LinuxSpeechDispatcherErrorCode {
  disposed,
  invalidArgument,
  textTooLarge,
  queueFull,
  runtimeUnavailable,
  daemonUnavailable,
  connectionFailed,
  connectionLost,
  timedOut,
  malformedReply,
  commandRejected,
}

/// A safe error. It never contains spoken text or a raw daemon reply.
final class LinuxSpeechDispatcherException implements Exception {
  const LinuxSpeechDispatcherException(this.code) : _wasReported = false;
  const LinuxSpeechDispatcherException._reported(this.code)
    : _wasReported = true;

  final LinuxSpeechDispatcherErrorCode code;
  final bool _wasReported;

  @override
  String toString() => 'LinuxSpeechDispatcherException(${code.name})';
}

/// A selectable voice advertised by the local eSpeak NG module.
final class LinuxSpeechVoice {
  /// Describes one selectable local synthesizer voice.
  const LinuxSpeechVoice({required this.name, required this.locale});

  /// The exact name accepted by `SET SELF SYNTHESIS_VOICE`.
  final String name;

  /// The language tag advertised for this voice.
  final String locale;

  @override
  bool operator ==(Object other) =>
      other is LinuxSpeechVoice && other.name == name && other.locale == locale;

  @override
  int get hashCode => Object.hash(name, locale);

  @override
  String toString() => '$name ($locale)';
}

final class _SsipReply {
  const _SsipReply(this.code, this.data);

  final int code;
  final List<String> data;
}

/// Small byte parser for SSIP's CRLF, three-digit, multiline replies.
final class _SsipReplyParser {
  _SsipReplyParser({required this.onReply, required this.onMalformed});

  static const _maxLineBytes = 64 * 1024;
  static const _maxReplyBytes = 2 * 1024 * 1024;
  static const _maxReplyLines = 32768;

  final void Function(_SsipReply reply) onReply;
  final void Function() onMalformed;
  final _line = <int>[];
  final _data = <String>[];
  var _replyBytes = 0;
  var _failed = false;

  void add(List<int> bytes) {
    if (_failed) return;
    for (final byte in bytes) {
      if (byte == 10) {
        if (_line.isEmpty || _line.last != 13) {
          _fail();
          return;
        }
        _line.removeLast();
        _parseLine();
        _line.clear();
        if (_failed) return;
      } else {
        if (byte == 0 ||
            (_line.isNotEmpty && _line.last == 13) ||
            _line.length >= _maxLineBytes) {
          _fail();
          return;
        }
        _line.add(byte);
      }
    }
  }

  void _parseLine() {
    _replyBytes += _line.length + 2;
    if (_replyBytes > _maxReplyBytes || _data.length >= _maxReplyLines) {
      _fail();
      return;
    }

    late final String line;
    try {
      line = utf8.decode(_line, allowMalformed: false);
      // log-hygiene: ignore _fail invokes onMalformed, which reports a typed error and closes the socket.
    } on FormatException {
      _fail();
      return;
    }
    if (line.length < 4 ||
        !_isDigit(line.codeUnitAt(0)) ||
        !_isDigit(line.codeUnitAt(1)) ||
        !_isDigit(line.codeUnitAt(2))) {
      _fail();
      return;
    }
    final separator = line.codeUnitAt(3);
    if (separator != 45 && separator != 32) {
      _fail();
      return;
    }
    final code = int.parse(line.substring(0, 3));
    if (separator == 45) {
      _data.add(line.substring(4));
      return;
    }

    final reply = _SsipReply(code, List.unmodifiable(_data));
    _data.clear();
    _replyBytes = 0;
    onReply(reply);
  }

  bool _isDigit(int value) => value >= 48 && value <= 57;

  void _fail() {
    if (_failed) return;
    _failed = true;
    _line.clear();
    _data.clear();
    onMalformed();
  }
}

extension on LinuxSpeechDispatcher {
  List<int> _encodeSpeech(String text) {
    if (text.contains('\u0000')) {
      throw _reported(LinuxSpeechDispatcherErrorCode.invalidArgument);
    }
    final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (utf8.encode(normalized).length > _linuxSpeechMaxTextBytes) {
      throw _reported(LinuxSpeechDispatcherErrorCode.textTooLarge);
    }
    final stuffed = normalized
        .split('\n')
        .map((line) => line.startsWith('.') ? '.$line' : line)
        .join('\r\n');
    final bytes = utf8.encode('$stuffed\r\n.\r\n');
    if (bytes.length > _linuxSpeechMaxTextBytes) {
      throw _reported(LinuxSpeechDispatcherErrorCode.textTooLarge);
    }
    return bytes;
  }

  String _socketPath() {
    final runtime =
        _runtimeDirectory ?? Platform.environment['XDG_RUNTIME_DIR'];
    final unsafeSegment = runtime?.split('/').any((part) => part == '..');
    if (runtime == null ||
        !runtime.startsWith('/') ||
        unsafeSegment == true ||
        runtime.contains('\u0000') ||
        runtime.contains('\r') ||
        runtime.contains('\n')) {
      throw _reported(LinuxSpeechDispatcherErrorCode.runtimeUnavailable);
    }
    return '$runtime/speech-dispatcher/speechd.sock';
  }

  void _validateLanguage(String language) {
    if (!_isLanguage(language)) {
      throw _reported(LinuxSpeechDispatcherErrorCode.invalidArgument);
    }
  }

  bool _isLanguage(String language) =>
      language.length <= 63 && _linuxSpeechLanguageTag.hasMatch(language);

  void _validateCommandValue(String value) {
    if (!_isSafeCommandValue(value)) {
      throw _reported(LinuxSpeechDispatcherErrorCode.invalidArgument);
    }
  }

  bool _isSafeCommandValue(String value) =>
      value.isNotEmpty &&
      utf8.encode(value).length <= 256 &&
      !value.runes.any((rune) => rune < 32 || rune == 127);

  double _clampFinite(double value, double minimum, double maximum) {
    if (!value.isFinite) {
      throw _reported(LinuxSpeechDispatcherErrorCode.invalidArgument);
    }
    return value.clamp(minimum, maximum).toDouble();
  }

  bool _isId(String value) {
    final id = int.tryParse(value);
    return id != null && id > 0;
  }

  void _notification(_SsipReply reply) {
    if (reply.data.isEmpty || reply.data.first != _currentMessageId) return;
    switch (reply.code) {
      case 701:
        _paused = false;
        _cancelCallbackSent = false;
        onStart?.call();
      case 702:
        _currentMessageId = null;
        _paused = false;
        onCompletion?.call();
      case 703:
        _clearCurrent(cancel: true);
      case 704:
        _paused = true;
        if (!_cancelCallbackSent) {
          _cancelCallbackSent = true;
          onCancel?.call();
        }
      case 705:
        _paused = false;
        _cancelCallbackSent = false;
        onStart?.call();
    }
  }

  LinuxSpeechDispatcherException _error(LinuxSpeechDispatcherErrorCode code) =>
      LinuxSpeechDispatcherException(code);

  LinuxSpeechDispatcherException _reported(
    LinuxSpeechDispatcherErrorCode code,
  ) {
    final error = LinuxSpeechDispatcherException._reported(code);
    onError?.call(error);
    return error;
  }
}

LinuxSpeechSocketAttempt _linuxSpeechDefaultConnector(String socketPath) {
  ConnectionTask<Socket>? task;
  var cancelled = false;
  final socket =
      Socket.startConnect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      ).then((value) {
        task = value;
        if (cancelled) value.cancel();
        return value.socket;
      });
  return LinuxSpeechSocketAttempt(
    socket: socket,
    cancel: () {
      cancelled = true;
      task?.cancel();
    },
  );
}

Future<void> _linuxSpeechDefaultDaemonSpawner() async {
  const environmentKeys = [
    'HOME',
    'LANG',
    'LC_ALL',
    'LC_CTYPE',
    'XDG_CONFIG_HOME',
    'XDG_RUNTIME_DIR',
    'DBUS_SESSION_BUS_ADDRESS',
    'PULSE_RUNTIME_PATH',
  ];
  final process = await Process.start(
    '/usr/bin/speech-dispatcher',
    const ['--spawn'],
    runInShell: false,
    includeParentEnvironment: false,
    environment: {
      for (final key in environmentKeys)
        if (Platform.environment[key] case final String value) key: value,
    },
  );
  try {
    final results = await Future.wait<Object?>([
      process.stdout.drain<Object?>(),
      process.stderr.drain<Object?>(),
      process.exitCode,
    ]).timeout(const Duration(seconds: 3));
    if (results.last != 0) {
      throw const ProcessException('speech-dispatcher', []);
    }
  } on TimeoutException {
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 1),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    rethrow;
  }
}

// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:unboundchat/services/voice/text_to_speech_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_tts');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
  });

  test('native Stop joins the SDK receipt before the start callback', () async {
    final sdk = FlutterTts();
    final stopEntered = Completer<void>();
    final stopReply = Completer<int>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'stop') {
        if (!stopEntered.isCompleted) stopEntered.complete();
        return stopReply.future;
      }
      return 1;
    });
    final service = TextToSpeechService(nativeTts: sdk);
    try {
      await service.speak('synthetic delayed native start');
      expect(calls.where((call) => call == 'speak'), hasLength(1));
      expect(
        service.isSpeaking,
        isTrue,
        reason: 'An acknowledged utterance retains pending native ownership.',
      );

      var completed = false;
      final stopped = service.stop().then((_) => completed = true);
      await Future<void>.delayed(Duration.zero);
      expect(
        calls.where((call) => call == 'stop'),
        hasLength(1),
        reason: 'A pending native utterance requires the actual SDK Stop.',
      );
      await stopEntered.future;
      expect(completed, isFalse);
      stopReply.complete(1);
      await stopped;
      expect(completed, isTrue);
      expect(service.isSpeaking, isFalse);
    } finally {
      if (!stopReply.isCompleted) stopReply.complete(1);
      await service.close();
    }
  });

  test('a late SDK start cannot revive an acknowledged native Stop', () async {
    final sdk = FlutterTts();
    messenger.setMockMethodCallHandler(channel, (_) async => 1);
    final service = TextToSpeechService(nativeTts: sdk);
    try {
      await service.speak('synthetic late callback');
      await sdk.platformCallHandler(const MethodCall('speak.onStart'));
      expect(service.isSpeaking, isTrue);
      await service.stop();
      expect(service.isSpeaking, isFalse);
      await sdk.platformCallHandler(const MethodCall('speak.onStart'));
      expect(service.isSpeaking, isFalse);
    } finally {
      await service.close();
    }
  });

  test('a callback after native close cannot revive disposed speech', () async {
    final sdk = FlutterTts();
    messenger.setMockMethodCallHandler(channel, (_) async => 1);
    final service = TextToSpeechService(nativeTts: sdk);
    await service.speak('synthetic disposed callback');
    await service.close();
    await sdk.platformCallHandler(const MethodCall('speak.onStart'));
    expect(service.isAvailable, isFalse);
    expect(service.isSpeaking, isFalse);
  });

  test(
    'a failed native Stop retains retry and never admits a new start',
    () async {
      final sdk = FlutterTts();
      var stops = 0;
      var starts = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'speak') starts++;
        if (call.method == 'stop') {
          stops++;
          if (stops < 3) {
            throw PlatformException(code: 'synthetic_stop_refused');
          }
        }
        return 1;
      });
      final service = TextToSpeechService(nativeTts: sdk);
      try {
        await service.speak('synthetic pending speech');
        await expectLater(service.stop(), throwsA(isA<PlatformException>()));
        expect(service.isSpeaking, isTrue);
        await expectLater(
          service.speak('replacement refuses unknown native stop'),
          throwsA(isA<PlatformException>()),
        );
        expect(starts, 1);
        await service.stop();
        expect(service.isSpeaking, isFalse);
        await service.speak('after the actual Stop receipt');
        expect(starts, 2);
      } finally {
        await service.close();
      }
    },
  );

  test('overlapping native Stop callers join one exact SDK receipt', () async {
    final sdk = FlutterTts();
    final reply = Completer<int>();
    var stops = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'stop') {
        stops++;
        if (stops == 1) return reply.future;
      }
      return 1;
    });
    final service = TextToSpeechService(nativeTts: sdk);
    try {
      await service.speak('synthetic coalesced stop');
      var completed = 0;
      final a = service.stop().then((_) => completed++);
      final b = service.stop().then((_) => completed++);
      await Future<void>.delayed(Duration.zero);
      expect(stops, 1);
      expect(completed, 0);
      reply.complete(1);
      await Future.wait([a, b]);
      expect(completed, 2);
    } finally {
      if (!reply.isCompleted) reply.complete(1);
      await service.close();
    }
  });

  test('native start refusal cannot leave a pending utterance', () async {
    final sdk = FlutterTts();
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'speak' ? 0 : 1,
    );
    final service = TextToSpeechService(nativeTts: sdk);
    try {
      await expectLater(service.speak('synthetic refusal'), throwsStateError);
      expect(service.isSpeaking, isFalse);
    } finally {
      await service.close();
    }
  });

  test(
    'a missing native Stop acknowledgement retains cleanup ownership',
    () async {
      final sdk = FlutterTts();
      var stops = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'stop' && ++stops == 1) return 0;
        return 1;
      });
      final service = TextToSpeechService(nativeTts: sdk);
      try {
        await service.speak('synthetic unacknowledged stop');
        await expectLater(service.stop(), throwsStateError);
        expect(service.isSpeaking, isTrue);
        await service.stop();
        expect(service.isSpeaking, isFalse);
      } finally {
        await service.close();
      }
    },
  );
}

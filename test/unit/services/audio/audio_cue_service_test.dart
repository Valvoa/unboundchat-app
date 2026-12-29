// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/audio/audio_cue_service.dart';

import '../../../helpers/silent_error_log_capture.dart';

class _CueCache extends AudioCache {
  @override
  Future<String> loadPath(String fileName) async => '/synthetic/$fileName';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Linux cues replay after each completed playback', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const playerChannel = MethodChannel('xyz.luan/audioplayers');
    const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
    const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
    final modes = <String, String>{};
    final sources = <String, String>{};
    final audiblePlays = <String, int>{};
    final disposed = <String>[];
    final cache = AudioCache.instance;
    AudioCache.instance = _CueCache();
    SharedPreferences.setMockInitialValues({'audio_cue_cache_version': '1'});
    PackageInfo.setMockInitialValues(
      appName: 'test',
      packageName: 'test',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );

    Future<void> emit(String id, String event) async {
      await messenger.handlePlatformMessage(
        'xyz.luan/audioplayers/events/$id',
        const StandardMethodCodec().encodeSuccessEnvelope({
          'event': event,
          'value': true,
        }),
        (_) {},
      );
    }

    messenger.setMockMethodCallHandler(globalChannel, (_) async => null);
    messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
    messenger.setMockMethodCallHandler(playerChannel, (call) async {
      final args = call.arguments as Map;
      final id = args['playerId'] as String;
      switch (call.method) {
        case 'create':
          modes[id] = 'ReleaseMode.release';
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        case 'setReleaseMode':
          modes[id] = args['releaseMode'] as String;
        case 'setSourceUrl':
          sources[id] = args['url'] as String;
          await emit(id, 'audio.onPrepared');
        case 'seek':
          expect(args['position'], 0);
          await emit(id, 'audio.onSeekComplete');
        case 'resume':
          if (sources.containsKey(id)) {
            audiblePlays.update(id, (count) => count + 1, ifAbsent: () => 1);
          }
        case 'getDuration':
        case 'getCurrentPosition':
          return 100;
        case 'dispose':
          sources.remove(id);
          disposed.add(id);
      }
      return null;
    });
    _answerAudioBackendProbe(messenger, (_) async => true);
    final service = AudioCueService();
    addTearDown(() async {
      await service.dispose();
      AudioCache.instance = cache;
      for (final id in modes.keys) {
        messenger.setMockMethodCallHandler(
          MethodChannel('xyz.luan/audioplayers/events/$id'),
          null,
        );
      }
      messenger.setMockMethodCallHandler(playerChannel, null);
      messenger.setMockMethodCallHandler(globalChannel, null);
      messenger.setMockMethodCallHandler(globalEvents, null);
    });

    await service.initialize();
    expect(sources, hasLength(AudioCue.values.length));
    for (final cue in AudioCue.values) {
      final id = sources.entries
          .singleWhere(
            (entry) => entry.value.endsWith(cue.assetPath.substring(7)),
          )
          .key;
      for (var cycle = 1; cycle <= 3; cycle++) {
        await service.play(cue);
        expect(audiblePlays[id], cycle, reason: '${cue.name} playback $cycle');
        // Model GStreamer's release-on-completion source lifetime.
        if (modes[id] == 'ReleaseMode.release') sources.remove(id);
        await emit(id, 'audio.onComplete');
        await Future<void>.delayed(Duration.zero);
      }
    }
    await service.dispose();
    expect(disposed, hasLength(AudioCue.values.length));
    expect(sources, isEmpty);
  }, skip: !Platform.isLinux);

  // The audioplayers plugin aborts the whole app when
  // GStreamer cannot build playbin, so a "no" from the runner must mean that
  // not one Linux player is ever created.
  for (final (label, reason, probe) in [
    ('cannot build playbin', 'playbin_missing', (MethodCall _) async => false),
    (
      'cannot answer',
      'probe_failed',
      (MethodCall _) async =>
          throw PlatformException(code: 'probe_failed', message: 'init_failed'),
    ),
  ]) {
    test('Linux cues build no player when the runner $label', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const playerChannel = MethodChannel('xyz.luan/audioplayers');
      const globalChannel = MethodChannel('xyz.luan/audioplayers.global');
      const globalEvents = MethodChannel('xyz.luan/audioplayers.global/events');
      final playerCalls = <String>[];
      final probes = <String>[];
      SharedPreferences.setMockInitialValues({
        'audio_cues_enabled': true,
        'audio_cue_cache_version': '1',
      });
      PackageInfo.setMockInitialValues(
        appName: 'test',
        packageName: 'test',
        version: '1',
        buildNumber: '1',
        buildSignature: '',
      );
      messenger.setMockMethodCallHandler(globalChannel, (_) async => null);
      messenger.setMockMethodCallHandler(globalEvents, (_) async => null);
      final cache = AudioCache.instance;
      AudioCache.instance = _CueCache();
      addTearDown(() => AudioCache.instance = cache);
      final playerIds = <String>{};
      // A faithful fake, so a build that wrongly creates players still
      // finishes and fails on the assertion below instead of hanging.
      messenger.setMockMethodCallHandler(playerChannel, (call) async {
        playerCalls.add(call.method);
        final id = (call.arguments as Map)['playerId'] as String;
        if (call.method == 'create' && playerIds.add(id)) {
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            (_) async => null,
          );
        }
        final event = switch (call.method) {
          'setSourceUrl' => 'audio.onPrepared',
          'seek' => 'audio.onSeekComplete',
          _ => null,
        };
        if (event != null) {
          await messenger.handlePlatformMessage(
            'xyz.luan/audioplayers/events/$id',
            const StandardMethodCodec().encodeSuccessEnvelope({
              'event': event,
              'value': true,
            }),
            (_) {},
          );
        }
        return null;
      });
      _answerAudioBackendProbe(messenger, (call) {
        probes.add(call.method);
        return probe(call);
      });
      final log = SilentErrorLogCapture()..install();
      final container = ProviderContainer();
      addTearDown(() {
        container.dispose();
        log.clear();
        _answerAudioBackendProbe(messenger, null);
        for (final id in playerIds) {
          messenger.setMockMethodCallHandler(
            MethodChannel('xyz.luan/audioplayers/events/$id'),
            null,
          );
        }
        messenger.setMockMethodCallHandler(playerChannel, null);
        messenger.setMockMethodCallHandler(globalChannel, null);
        messenger.setMockMethodCallHandler(globalEvents, null);
      });

      final service = container.read(audioCueServiceProvider);
      await service.initialize();
      for (final cue in AudioCue.values) {
        await service.play(cue);
      }

      expect(playerCalls, isEmpty, reason: 'no audioplayers call at all');
      expect(probes, ['audioBackendAvailable']);
      expect(service.enabled, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getBool('audio_cues_enabled'),
        isTrue,
        reason: 'audio is off for this session only',
      );
      final unavailable = log.lines
          .where((line) => line.contains('event=ui.audio_backend.degraded'))
          .toList();
      expect(unavailable, hasLength(1));
      expect(unavailable.single, contains('reason=$reason'));
    }, skip: !Platform.isLinux);
  }
}

void _answerAudioBackendProbe(
  TestDefaultBinaryMessenger messenger,
  Future<Object?> Function(MethodCall call)? answer,
) => messenger.setMockMethodCallHandler(
  const MethodChannel('com.marko.unboundchat/desktop'),
  answer == null
      ? null
      : (call) async => call.method == 'audioBackendAvailable'
            ? await answer(call)
            : throw MissingPluginException(call.method),
);

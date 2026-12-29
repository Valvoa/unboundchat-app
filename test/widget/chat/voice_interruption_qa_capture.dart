// SPDX-License-Identifier: MIT
// Explicit-run capture of an interrupted hold-to-record take in the ordinary
// chat and the agent chat. It runs only with --dart-define=VOICE_QA_RUN=master
// or =merge; test discovery ignores it because its name does not end in
// _test.dart. Audio is synthetic and every platform channel is a closure.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:record/record.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/presentation/widgets/attachment_preview.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/hermes/hermes_voice_recorder.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/voice_wav.dart';

const _run = String.fromEnvironment('VOICE_QA_RUN');
const _rootKey = ValueKey('voice-qa-root');
const _interrupted = 'Recording was interrupted. Please try again.';
const _outputNames = {
  'chat_interrupted_light.png',
  'chat_interrupted_dark.png',
  'hermes_interrupted_light.png',
  'hermes_interrupted_dark.png',
  'manifest.json',
};
const _pathChannel = MethodChannel('plugins.flutter.io/path_provider');
const _storageChannel = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);
const _recordChannel = MethodChannel('com.llfbandit.record/messages');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_run.isEmpty) {
    test('voice interruption capture needs VOICE_QA_RUN', () {}, skip: true);
    return;
  }
  if (_run != 'master' && _run != 'merge') {
    test('VOICE_QA_RUN accepts only master or merge', () {
      fail('VOICE_QA_RUN must be master or merge, got "$_run"');
    });
    return;
  }
  final out = Directory('build/voice-interruption-qa/$_run');
  final identity = LocalDataIdentity.authenticated('synthetic-voice-qa');
  final pngs = <String, List<int>>{};
  final cases = <Map<String, Object?>>[];

  // Refuses an output location it could not own, before anything is written.
  void guardOutput() {
    for (final path in ['build', 'build/voice-interruption-qa', out.path]) {
      if (FileSystemEntity.isLinkSync(path)) {
        fail('$path is a symlink; nothing was written');
      }
    }
    if (!out.existsSync()) return;
    for (final entry in out.listSync(followLinks: false)) {
      final name = p.basename(entry.path);
      if (!_outputNames.contains(name)) {
        fail('${out.path} holds unexpected entry $name; nothing was written');
      }
      if (entry is! File) {
        fail('${out.path}/$name is not a plain file; nothing was written');
      }
    }
  }

  setUpAll(guardOutput);
  setUpAll(loadDesignGoldenFonts);

  Future<void> capture(
    WidgetTester tester,
    String chat,
    Brightness brightness,
  ) async {
    final name = '${chat}_interrupted_${brightness.name}';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    final sinks = <String, MockStreamHandlerEventSink>{};
    final eventIds = <String>{};
    final paths = <String, String>{};
    String? activeId;
    var recording = false;
    var starts = 0;
    var sends = 0;
    Directory? work;
    AppDatabase? db;
    AudioRecorderService? service;

    // Real file work completes outside the fake clock, so a wait alternates.
    Future<void> waitFor(String what, bool Function() done) async {
      final clock = Stopwatch()..start();
      while (!done()) {
        if (clock.elapsed > const Duration(seconds: 10)) {
          fail('timed out waiting for $what');
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
        await tester.pump();
      }
    }

    // Unmounts and closes the stores once, whichever caller comes first.
    var retired = false;
    Future<void> retire() async {
      if (retired) return;
      retired = true;
      await tester.pumpWidget(const SizedBox.shrink());
      service?.dispose();
      await tester.pump(const Duration(seconds: 5));
      var released = false;
      final release = () async {
        await db?.close();
        await HermesMediaVault.releaseClosedPartition(identity);
      }().whenComplete(() => released = true);
      await waitFor('the database and vault release', () => released);
      await release;
    }

    addTearDown(() async {
      try {
        await retire();
        for (final channel in [_pathChannel, _storageChannel, _recordChannel]) {
          messenger.setMockMethodCallHandler(channel, null);
        }
        for (final id in eventIds) {
          messenger.setMockStreamHandler(
            EventChannel('com.llfbandit.record/events/$id'),
            null,
          );
        }
        AppDirectories.clearCache();
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        debugDefaultTargetPlatformOverride = null;
        PlatformUI.debugIsDesktopOverride = null;
      } finally {
        final dir = work;
        if (dir != null && dir.existsSync()) dir.deleteSync(recursive: true);
      }
    });

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    PlatformUI.debugIsDesktopOverride = false;
    tester.view.physicalSize = const Size(412 * 2, 892 * 2);
    tester.view.devicePixelRatio = 2;
    work = Directory('build').createTempSync('voice-qa-work-').absolute;
    for (final dir in ['support', 'tmp', 'chat']) {
      Directory('${work.path}/$dir').createSync();
    }
    await initTestPreferences(values: {'helper_transcription_enabled': false});

    messenger.setMockMethodCallHandler(
      _pathChannel,
      (call) async => switch (call.method) {
        'getApplicationSupportDirectory' => '${work!.path}/support',
        'getTemporaryDirectory' => '${work!.path}/tmp',
        _ => null,
      },
    );
    messenger.setMockMethodCallHandler(
      _storageChannel,
      (call) async => call.method == 'read' ? '12' * 32 : null,
    );
    messenger.setMockMethodCallHandler(_recordChannel, (call) async {
      calls.add(call.method);
      final args = (call.arguments as Map?) ?? const {};
      final id = args['recorderId'] as String?;
      switch (call.method) {
        case 'create':
          eventIds.add(id!);
          messenger.setMockStreamHandler(
            EventChannel('com.llfbandit.record/events/$id'),
            MockStreamHandler.inline(
              onListen: (_, sink) {
                sinks[id] = sink;
              },
            ),
          );
          return null;
        case 'hasPermission' || 'isEncoderSupported':
          return true;
        case 'isPaused':
          return false;
        case 'start':
          final path = args['path'] as String;
          File(path).writeAsBytesSync(voiceWav(milliseconds: 2000));
          starts++;
          paths[id!] = path;
          activeId = id;
          recording = true;
          sinks[id]!.success(RecordState.record.index);
          return null;
        case 'isRecording':
          return recording;
        case 'stop':
          recording = false;
          return paths[id];
        case 'cancel':
          recording = false;
          final file = File(paths[id] ?? '');
          if (file.existsSync()) file.deleteSync();
          return null;
        case 'getAmplitude':
          return {'current': -20.0, 'max': -10.0};
        case 'dispose':
          sinks.remove(id);
          return null;
        default:
          return null;
      }
    });

    late final List<Override> overrides;
    late final Widget composer;
    late final Finder mic;
    if (chat == 'chat') {
      final recorder = service = AudioRecorderService(
        temporaryDirectoryProvider: () async => Directory('${work!.path}/chat'),
      );
      final result = createTestOverrides(
        models: [testModelOpenAI],
        audioRecorderService: recorder,
      );
      db = result.db;
      overrides = [
        ...result.overrides,
        ...streamOverrides(),
        selectedModelKeyProvider.overrideWithBuild(
          (_, _) => testModelOpenAI.uniqueKey,
        ),
      ];
      composer = ChatInput(
        attachmentOwner: const ValueKey('qa-composer'),
        onSend: (_, _, {onAccepted}) => true,
        onSendAudio: (_, _, {onAccepted}) async {
          sends++;
          return true;
        },
      );
      mic = find.byKey(const ValueKey('chat-composer-mic'));
    } else {
      final hermesDb = db = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: identity,
      );
      final vault = DriftHermesMessengerRepository(hermesDb).createMediaVault(
        identity: identity,
        admission: LocalDataWorkAdmissionBarrier(identity),
        exports: LocalDataExportOperationBarrier(),
        isCurrent: () => true,
      );
      HermesMediaPicker? picker;
      HermesVoiceRecorder? recorder;
      overrides = const [];
      // The lock is read from the container that renders this composer.
      composer = Consumer(
        builder: (context, ref, _) {
          final lock = ref.read(appLockServiceProvider.notifier);
          final media = picker ??= HermesMediaPicker(
            vault: vault,
            platformInteractions: lock,
            files: FilePickerService(
              identity: identity,
              platformInteractions: lock,
            ),
          );
          return HermesChatInput(
            onSend: (_) async {},
            mediaPicker: media,
            voiceRecorder: recorder ??= HermesVoiceRecorder(
              vault: vault,
              picker: media,
              platformInteractions: lock,
            ),
            onSendMedia: (_, _) async => sends++,
          );
        },
      );
      mic = find.byTooltip('Record voice');
    }

    await tester.pumpWidget(
      RepaintBoundary(
        key: _rootKey,
        child: createTestApp(
          overrides: overrides,
          theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
          child: AppCanvas(
            child: Scaffold(
              body: Column(
                children: [
                  const Expanded(child: SizedBox()),
                  composer,
                ],
              ),
            ),
          ),
        ),
      ),
    );

    int staged() {
      final preview = find.byType(AttachmentPreview);
      final tray = find.byType(MediaDraftTray);
      return (preview.evaluate().isEmpty
              ? 0
              : tester.widget<AttachmentPreview>(preview).attachments.length) +
          (tray.evaluate().isEmpty
              ? 0
              : tester.widget<MediaDraftTray>(tray).drafts.length);
    }

    await tester.pumpAndSettle();
    expect(mic, findsOneWidget);
    final gesture = await tester.startGesture(tester.getCenter(mic));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await waitFor('the recorder start', () => starts > 0);
    sinks[activeId]!.success(RecordState.pause.index);
    await waitFor(
      'the interruption outcome',
      () => find.text(_interrupted).evaluate().isNotEmpty || staged() == 1,
    );
    // Let the outcome finish its entrance motion before it is pictured.
    await tester.pump(const Duration(milliseconds: 600));
    final toastShown = find.text(_interrupted).evaluate().isNotEmpty;
    final stagedCount = staged();

    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(_rootKey),
    );
    final png = await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 2);
      try {
        final encoded = await image.toByteData(format: ui.ImageByteFormat.png);
        final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        final pixels = <int>{};
        for (var i = 0; raw != null && i + 4 <= raw.lengthInBytes; i += 4) {
          if (pixels.add(raw.getUint32(i)) && pixels.length > 1) break;
        }
        expect(pixels.length, greaterThan(1), reason: '$name is one colour');
        return encoded?.buffer.asUint8List();
      } finally {
        image.dispose();
      }
    });
    expect(png, isNotNull);
    expect(png, isNotEmpty, reason: '$name encoded to an empty PNG');
    final takeFileExists = chat == 'chat'
        ? File(paths[activeId] ?? '').existsSync()
        : null;

    await gesture.up();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    final sendCallsAfterRelease = sends;
    // The binding checks timers and foundation overrides before tear-downs.
    await retire();
    debugDefaultTargetPlatformOverride = null;

    expect(starts, 1, reason: '$name must start exactly one take');
    expect(tester.takeException(), isNull);
    pngs['$name.png'] = png!;
    cases.add({
      'case': name,
      'png': '$name.png',
      'pngBytes': png.length,
      'toastShown': toastShown,
      'staged': stagedCount,
      'sendCallsAfterRelease': sendCallsAfterRelease,
      'takeFileExists': takeFileExists,
      'startCalls': starts,
      'channelCalls': List.of(calls),
    });
  }

  for (final chat in ['chat', 'hermes']) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets(
        '$chat interrupted take, ${brightness.name}',
        (tester) => capture(tester, chat, brightness),
      );
    }
  }

  test('writes the four pictures and the manifest', () {
    if (pngs.length != 4) {
      fail('only ${pngs.length} of 4 cases captured; nothing was written');
    }
    guardOutput();
    out.createSync(recursive: true);
    for (final entry in pngs.entries) {
      File('${out.path}/${entry.key}').writeAsBytesSync(entry.value);
    }
    final manifest = File('${out.path}/manifest.json');
    manifest.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert({'run': _run, 'cases': cases}),
    );
    expect(manifest.existsSync(), isTrue);
  });
}

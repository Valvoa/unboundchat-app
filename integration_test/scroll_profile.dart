// SPDX-License-Identifier: MIT
// Offline profile harness. Run with --profile --no-pub; never uses app data.
// Representative fixtures, not a claim about live Hermes availability.
// On Linux, run the paging scenario with:
// flutter run -d linux --profile --no-pub --dart-define-from-file=config/production.json --dart-define=UNBOUND_DISABLE_HERMES=true --dart-define=SCROLL_PAGING=true -t integration_test/scroll_profile.dart
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/processed_markdown_cache.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/jump_to_latest_button.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../test/helpers/test_app.dart';
import '../test/helpers/test_provider_overrides.dart';

const _label = String.fromEnvironment('SCROLL_LABEL', defaultValue: 'baseline');
const _dark = bool.fromEnvironment('SCROLL_DARK');
const _paging = bool.fromEnvironment('SCROLL_PAGING');
const _longChatCount = 2000;
final _buttonKey = GlobalKey();
final _frames = <ui.FrameTiming>[];
var _collecting = false;
var _buttonUpdates = 0;
Widget? _lastButton;
late Uint8List _imageBytes;

void _sampleButton(Duration _) {
  if (_collecting) {
    void visit(Element element) {
      if (element.widget is InkWell) {
        if (_lastButton != null && !identical(_lastButton, element.widget)) {
          _buttonUpdates++;
        }
        _lastButton = element.widget;
      } else {
        element.visitChildren(visit);
      }
    }

    _buttonKey.currentContext?.visitChildElements(visit);
  }
  SchedulerBinding.instance.addPostFrameCallback(_sampleButton);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid &&
      (await PackageInfo.fromPlatform()).packageName !=
          'com.marko.unboundchat.researchdiagnostic') {
    throw StateError(
      'Scroll profiling requires the diagnostic Android package',
    );
  }
  await initTestPreferences();
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawPaint(Paint()..color = const Color(0xff257da0));
  final picture = recorder.endRecording();
  final image = await picture.toImage(1200, 800);
  _imageBytes = (await image.toByteData(
    format: ui.ImageByteFormat.png,
  ))!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  final fixture = createTestOverrides();
  final messages = List.generate(
    300,
    (i) => Message(
      id: i + 1,
      conversationId: 1,
      role: i % 3 == 0 ? MessageRole.user : MessageRole.assistant,
      content: _content(i),
      createdAt: DateTime(2026, 10, 10, 12).add(Duration(minutes: i)),
      status: MessageStatus.sent,
      webSearchUsed: false,
      localRevision: 1,
      pendingSync: false,
      isDeleted: false,
    ),
  );
  final rich = [
    for (final message in messages)
      HermesConversationMessage(
        message: message,
        textFormat: HermesTextFormat.markdown,
        reply: null,
        reactions: const [],
        relayBinding: null,
      ),
  ];
  final media = HermesStoredMedia(
    version: const HermesMediaAssetVersion(
      '22222222-2222-4222-8222-222222222222',
      1,
    ),
    direction: HermesMessageDirection.inbound,
    kind: HermesMediaKind.image,
    mimeType: 'image/png',
    displayName: 'fixture.png',
    state: HermesMediaAssetState.ready,
    size: _imageBytes.length,
    sha256: null,
    ciphertextSize: null,
    ciphertextSha256: null,
  );
  final overrides = <Override>[
    ...fixture.overrides,
    ...streamOverrides(settled: true),
    hermesMediaVaultProvider.overrideWithValue(_FixtureVault()),
    hermesMessageMediaProvider.overrideWith(
      (ref, id) => Stream.value(id % 9 == 0 ? media : null),
    ),
  ];
  if (_paging) {
    try {
      await _profileHermesPaging(fixture.db, overrides);
    } finally {
      await fixture.db.close();
    }
    await _finish();
    return;
  }
  final scroll = ChatScrollController(
    scrollTargetMessageId: null,
    onScrolledToTarget: () {},
  );
  final hermes = HermesMessageHistoryController();
  SchedulerBinding.instance.addTimingsCallback((timings) {
    if (_collecting) _frames.addAll(timings);
  });
  SchedulerBinding.instance.addPostFrameCallback(_sampleButton);
  for (final kind in ['ai', 'hermes']) {
    runApp(
      createTestApp(
        overrides: overrides,
        theme: _dark ? AppTheme.dark : AppTheme.light,
        child: Scaffold(
          body: kind == 'ai'
              ? Stack(
                  children: [
                    ChatMessageList(
                      messages: messages,
                      conversationId: 1,
                      scroll: scroll,
                      highlightQuery: null,
                      searchNavigationTarget: null,
                      onMessagesComputed: (_) {},
                      onTapImage: (_) {},
                      onRetryFailedAssistant: (_) {},
                      onDeleteMessage: (_) async {},
                      onRegenerateAssistant: (_) {},
                      onEditUserMessage: (_) {},
                      historyActionsEnabled: true,
                      onRefineResearch: (_, _) {},
                      onResumeAgentRun: (_, _) async {},
                    ),
                    Positioned(
                      right: 16,
                      bottom: 160,
                      child: JumpToLatestButton(
                        key: _buttonKey,
                        scroll: scroll,
                      ),
                    ),
                  ],
                )
              : HermesMessageHistory(
                  messages: messages,
                  richMessages: rich,
                  controller: hermes,
                  mediaEnabled: true,
                  canReply: true,
                ),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(seconds: 4));
    // Warm the renderer before measurement, then return to newest.
    await _gesture(true, slow: false);
    if (kind == 'ai') {
      scroll.scrollToLatest();
    } else {
      hermes.scrollToBottom();
    }
    await Future<void>.delayed(const Duration(seconds: 2));
    _frames.clear();
    _buttonUpdates = 0;
    stdout.writeln('SCROLL_BEGIN $_label $kind');
    // Sample all thirds of the history. Navigation itself is not scroll cost.
    for (final anchor in [0, 100, 200]) {
      if (kind == 'ai') {
        scroll.itemScrollController.jumpTo(index: anchor);
      } else {
        hermes.scrollToMessage(
          messageIndex: messages.length - 1 - anchor,
          messageCount: messages.length,
          duration: Duration.zero,
        );
      }
      await Future<void>.delayed(const Duration(seconds: 2));
      _lastButton = null;
      stdout.writeln(
        'SCROLL_WINDOW_BEGIN $_label $kind $anchor ${developer.Timeline.now}',
      );
      _collecting = true;
      for (var i = 0; i < 16; i++) {
        await _gesture(i < 8, slow: i % 3 == 0);
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      _collecting = false;
      stdout.writeln(
        'SCROLL_WINDOW_END $_label $kind $anchor ${developer.Timeline.now}',
      );
    }
    final build = [
      for (final f in _frames) f.buildDuration.inMicroseconds / 1000,
    ];
    final raster = [
      for (final f in _frames) f.rasterDuration.inMicroseconds / 1000,
    ];
    final total = [for (var i = 0; i < build.length; i++) build[i] + raster[i]];
    final result = {
      'label': _label,
      'kind': kind,
      'dark': _dark,
      'refreshHz':
          ui.PlatformDispatcher.instance.views.first.display.refreshRate,
      'frames': _frames.length,
      'buttonUpdates': _buttonUpdates,
      'markdownCacheEntries': ProcessedMarkdownCache.shared.length,
      'markdownCacheBytes': ProcessedMarkdownCache.shared.bytes,
      'build': _stats(build),
      'raster': _stats(raster),
      'sum': _stats(total),
      'buildOver8_33': build.where((t) => t > 1000 / 120).length,
      'rasterOver8_33': raster.where((t) => t > 1000 / 120).length,
      'buildOver16_7': build.where((t) => t > 16.7).length,
      'rasterOver16_7': raster.where((t) => t > 16.7).length,
      'sumOver8_33': total.where((t) => t > 1000 / 120).length,
      'sumOver16_7': total.where((t) => t > 16.7).length,
    };
    stdout.writeln('SCROLL_RESULT ${jsonEncode(result)}');
  }
  runApp(const SizedBox.shrink());
  await Future<void>.delayed(const Duration(seconds: 1));
  scroll.dispose();
  hermes.dispose();
  await fixture.db.close();
  final prepareTimes = <double>[];
  for (var pass = 0; pass < 5; pass++) {
    for (final message in messages.where(
      (m) => m.role == MessageRole.assistant,
    )) {
      final clock = Stopwatch()..start();
      processMessageMarkdown(message.content);
      prepareTimes.add(clock.elapsedMicroseconds / 1000);
    }
  }
  stdout.writeln('SCROLL_PREPARE ${jsonEncode(_stats(prepareTimes))}');
  await _finish();
}

Future<void> _finish() async {
  stdout.writeln('SCROLL_DONE $_label');
  // Give Android's VM stdout subscriber time to receive the completion receipt.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  exit(0);
}

Future<void> _profileHermesPaging(
  AppDatabase db,
  List<Override> overrides,
) async {
  final repository = DriftHermesMessengerRepository(
    db,
    iconOwnerIsCurrent: () => false,
  );
  final channel = await repository.bindChannel(
    gatewayId: 'paging-profile',
    localDeviceId: '11111111-1111-4111-8111-111111111111',
    channelId: 'long-transcript',
    displayName: 'Synthetic long transcript',
  );
  await repository.settleIconAssignments();
  await _seedLongHistory(db, channel.conversationId);

  Future<List<HermesConversationMessage>> load(int limit) => repository
      .watchRichConversationMessages(channel.conversationId, limit: limit)
      .first;
  final initial = await load(hermesTranscriptWindowSize);
  if (initial.length != hermesTranscriptWindowSize) {
    throw StateError('Expected a full initial profile window');
  }
  final visible = ValueNotifier(initial);
  final controller = HermesMessageHistoryController();
  final frames = <ui.FrameTiming>[];
  var collecting = false;
  Completer<void>? request;
  void collect(List<ui.FrameTiming> timings) {
    if (collecting) frames.addAll(timings);
  }

  final scheduler = SchedulerBinding.instance;
  scheduler.addTimingsCallback(collect);
  try {
    runApp(
      createTestApp(
        overrides: overrides,
        theme: _dark ? AppTheme.dark : AppTheme.light,
        child: Scaffold(
          body: ValueListenableBuilder<List<HermesConversationMessage>>(
            valueListenable: visible,
            builder: (_, rows, _) => HermesMessageHistory(
              messages: [for (final row in rows) row.message],
              richMessages: rows,
              controller: controller,
              hasMoreOlder: rows.length < _longChatCount,
              onLoadOlder: () {
                final boundary = request;
                if (boundary != null && !boundary.isCompleted) {
                  boundary.complete();
                }
              },
              mediaEnabled: true,
              canReply: true,
            ),
          ),
        ),
      ),
    );
    await Future<void>.delayed(const Duration(seconds: 4));
    await _gesture(true, slow: false);

    for (var boundary = 0; boundary < 4; boundary++) {
      final before = visible.value.length;
      final next = before + hermesTranscriptWindowGrowth;
      // Skip the long approach, stopping outside the widget's paging zone.
      // The measured drag must enter the zone and request the grow itself.
      controller.scrollToMessage(
        messageIndex: 24,
        messageCount: before,
        duration: Duration.zero,
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      final signal = request = Completer<void>();
      collecting = true;
      await Future.wait([
        _dragToPage(signal, frames),
        signal.future.then((_) async {
          final grown = await load(next);
          if (grown.length != next) {
            throw StateError(
              'Expected $next profile rows, got ${grown.length}',
            );
          }
          visible.value = grown;
          await scheduler.endOfFrame;
        }),
      ], eagerError: true);
      request = null;
      // Include timings for the rebuilt window even if its query was slow.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      collecting = false;
      final result = {
        'label': _label,
        'dark': _dark,
        'refreshHz':
            ui.PlatformDispatcher.instance.views.first.display.refreshRate,
        'from': before,
        'to': next,
        'frames': frames.length,
        'buildMs': _stats([
          for (final frame in frames) frame.buildDuration.inMicroseconds / 1000,
        ]),
        'rasterMs': _stats([
          for (final frame in frames)
            frame.rasterDuration.inMicroseconds / 1000,
        ]),
      };
      stdout.writeln('SCROLL_PAGED_RESULT ${jsonEncode(result)}');
    }
  } finally {
    scheduler.removeTimingsCallback(collect);
    runApp(const SizedBox.shrink());
    await scheduler.endOfFrame;
    controller.dispose();
    visible.dispose();
  }
}

Future<void> _dragToPage(
  Completer<void> signal,
  List<ui.FrameTiming> frames,
) async {
  for (var drag = 0; drag < 32 && !signal.isCompleted; drag++) {
    frames.clear();
    await _gesture(true, slow: false);
    if (!signal.isCompleted) {
      // Drain this attempt's timing batch before resetting the sample.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
    }
  }
  if (!signal.isCompleted) {
    throw StateError(
      'The profile drag did not reach the older-message boundary',
    );
  }
}

Future<void> _seedLongHistory(AppDatabase db, int conversationId) async {
  final channel = await (db.select(
    db.hermesChannelBindings,
  )..where((row) => row.conversationId.equals(conversationId))).getSingle();
  final start = DateTime.utc(2026, 10, 10, 12);
  await db.batch((batch) {
    for (var id = 1; id <= _longChatCount; id++) {
      final user = id % 6 == 0;
      batch.insert(
        db.messages,
        MessagesCompanion.insert(
          id: Value(id),
          conversationId: conversationId,
          role: user ? MessageRole.user : MessageRole.assistant,
          content: _content(id),
          createdAt: Value(start.add(Duration(minutes: id))),
          status: MessageStatus.sent,
        ),
      );
      batch.insert(
        db.hermesMessageBindings,
        HermesMessageBindingsCompanion.insert(
          id: Value(id),
          channelBindingId: channel.id,
          localMessageId: id,
          author: user
              ? HermesMessageAuthor.user
              : HermesMessageAuthor.assistant,
          direction: user
              ? HermesMessageDirection.outbound
              : HermesMessageDirection.inbound,
          relayMessageId: Value('fixture-$id'),
          sequence: Value(id),
        ),
      );
      batch.insert(
        db.hermesMessageRichStates,
        HermesMessageRichStatesCompanion.insert(
          messageBindingId: Value(id),
          textFormat: const Value(HermesTextFormat.markdown),
        ),
      );
    }
  });
}

Future<void> _gesture(bool older, {required bool slow}) async {
  final view = ui.PlatformDispatcher.instance.views.first;
  final size = view.physicalSize / view.devicePixelRatio;
  final start = Offset(size.width * .5, size.height * (older ? .28 : .78));
  final delta = size.height * (older ? .5 : -.5);
  final clock = Stopwatch()..start();
  GestureBinding.instance.handlePointerEvent(
    PointerDownEvent(pointer: 1, position: start, timeStamp: clock.elapsed),
  );
  final steps = slow ? 40 : 12;
  for (var i = 1; i <= steps; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 16));
    GestureBinding.instance.handlePointerEvent(
      PointerMoveEvent(
        pointer: 1,
        position: start + Offset(0, delta * i / steps),
        delta: Offset(0, delta / steps),
        timeStamp: clock.elapsed,
      ),
    );
  }
  GestureBinding.instance.handlePointerEvent(
    PointerUpEvent(
      pointer: 1,
      position: start + Offset(0, delta),
      timeStamp: clock.elapsed,
    ),
  );
  await Future<void>.delayed(const Duration(milliseconds: 650));
}

Map<String, double> _stats(List<double> values) {
  if (values.isEmpty) throw StateError('No profile frames captured');
  values.sort();
  double p(double q) => values[((values.length - 1) * q).round()];
  return {'p50': p(.5), 'p90': p(.9), 'p99': p(.99), 'max': values.last};
}

String _content(int i) => switch (i % 6) {
  0 => 'Question $i: please compare these choices. ' * 3,
  1 =>
    '## Answer $i\n\nA **bold** choice with a [link](https://example.invalid).\n\n- First choice\n- Second choice\n\n' *
        4,
  2 =>
    '```dart\nint answer$i(int n) {\n  return n * 2;\n}\n```\n\nA code example.\n' *
        3,
  4 =>
    'Table $i\n\n| Name | Value |\n|---|---|\n| Alpha | 12 |\n| Beta | 24 |\n' *
        3,
  3 => 'A long plain reply $i. ' * 30,
  _ when i % 12 == 5 =>
    '![Fixture](data:image/png;base64,${base64Encode(_imageBytes)})',
  _ =>
    '🔎 Searching the web\n\nFound useful results for example $i.\n\n**Summary:** this is representative fixture text.\n' *
        4,
};

class _FixtureVault implements HermesMediaVaultPort {
  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      _imageBytes;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file IO in fixture');
}

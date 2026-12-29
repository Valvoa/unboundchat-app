// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'dart:async';
import 'dart:convert';

import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/composer/hold_to_record_control.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';
import 'package:unboundchat/shared/widgets/composer/recording_indicators.dart';

import '../../helpers/test_app.dart';

const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('11111111-1111-4111-8111-111111111111', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.document,
  mimeType: 'text/plain',
  displayName: 'A long synthetic document with an optional caption.txt',
  state: HermesMediaAssetState.ready,
  size: 3,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

final class _Picker implements HermesMediaPickerPort {
  bool held = false;
  int picks = 0;
  Completer<void>? cleanupBarrier;
  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    picks++;
    held = true;
    try {
      final hold = isCurrent() ? use(_asset) : Future<void>.value();
      onReport?.call(const HermesMediaPickReport(accepted: 1, rejected: 0));
      await hold;
      await cleanupBarrier?.future;
    } finally {
      held = false;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected export');
}

final class _BusyPicker implements HermesMediaPickerPort {
  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async => throw OwnedFileLockBusy();
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected call');
}

/// A native picker sheet that can be dismissed without selecting a file.
final class _PendingPicker implements HermesMediaPickerPort {
  final selection = Completer<void>();
  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    await selection.future;
    onReport?.call(const HermesMediaPickReport(accepted: 0, rejected: 0));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected picker call');
}

final class _Recorder implements HermesVoiceRecorderPort {
  int recordings = 0;
  @override
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required void Function(HermesVoiceState) onState,
    required Future<void> Function(HermesStoredMedia) use,
    void Function()? onMaxDuration,
  }) async {
    recordings++;
    if (isCurrent()) await use(_asset);
  }

  @override
  Future<bool> hasPermission() async => true;
  @override
  Stream<double> get amplitudeChanges => const Stream<double>.empty();
  @override
  void cancel() {}
  @override
  void stop() {}
}

const _voiceAsset = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.voice,
  mimeType: 'audio/wav',
  displayName: 'voice.wav',
  state: HermesMediaAssetState.ready,
  size: 48,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

/// Stands in for [HermesVoiceRecorder] with the same lifetime contract: one
/// long `record()` call owns a plaintext temporary file ([tempHeld]) until it
/// returns, and `stop`/`cancel` only decide what that call does with it.
final class _HoldRecorder implements HermesVoiceRecorderPort {
  bool granted = true;

  /// Refuses the take after the vault opened its temporary file.
  bool startFails = false;
  bool cancelSubscriptionFails = false;
  Object? recordFailure;
  Object? importFailure;
  int permissionChecks = 0;
  int records = 0;
  int stops = 0;
  int cancels = 0;

  /// True exactly while the vault owns undeleted plaintext for this take.
  bool tempHeld = false;

  /// Blocks between the stop and the hand-off, to drive the stale-result path.
  Completer<void>? importBarrier;
  Completer<void>? cleanupBarrier;
  Completer<void>? startBarrier;
  Completer<bool>? permissionBarrier;

  Completer<bool>? _choice;
  void Function(HermesVoiceState)? _onState;
  final _amplitude = StreamController<double>.broadcast();

  void emitAmplitude(double value) => _amplitude.add(value);

  /// Mirrors the real recorder's native-interruption handling.
  void interrupt() {
    _onState?.call(HermesVoiceState.interrupted);
    cancel();
  }

  Future<void> dispose() => _amplitude.close();

  @override
  Future<bool> hasPermission() async {
    permissionChecks++;
    return permissionBarrier == null ? granted : permissionBarrier!.future;
  }

  @override
  Stream<double> get amplitudeChanges {
    if (cancelSubscriptionFails) {
      cancelSubscriptionFails = false;
      return StreamController<double>(
        onCancel: () async {
          throw StateError('Synthetic subscription cleanup failure');
        },
      ).stream;
    }
    return _amplitude.stream;
  }

  @override
  void stop() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(true);
  }

  @override
  void cancel() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) {
      cancels++;
      choice.complete(false);
    }
  }

  @override
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required void Function(HermesVoiceState) onState,
    required Future<void> Function(HermesStoredMedia) use,
    void Function()? onMaxDuration,
  }) async {
    records++;
    tempHeld = true;
    _onState = onState;
    final choice = Completer<bool>();
    _choice = choice;
    onState(HermesVoiceState.starting);
    try {
      if (recordFailure case final error?) throw error;
      await startBarrier?.future;
      if (!isCurrent() || (choice.isCompleted && !await choice.future)) return;
      if (startFails) {
        onState(HermesVoiceState.interrupted);
        return;
      }
      onState(HermesVoiceState.recording);
      final keep = await choice.future;
      if (!keep) return;
      stops++;
      onState(HermesVoiceState.importing);
      await importBarrier?.future;
      if (importFailure case final error?) throw error;
      // Intentionally unguarded: the composer owns the staleness decision.
      await use(_voiceAsset);
    } finally {
      await cleanupBarrier?.future;
      _choice = null;
      _onState = null;
      tempHeld = false;
      onState(HermesVoiceState.idle);
    }
  }
}

/// One staged attachment fixture; the trailing digits keep every id distinct.
HermesStoredMedia _staged(
  int index, {
  HermesMediaKind kind = HermesMediaKind.document,
  bool unknownSize = false,
}) => HermesStoredMedia(
  version: HermesMediaAssetVersion(
    '11111111-1111-4111-8111-${index.toString().padLeft(12, '0')}',
    1,
  ),
  direction: HermesMessageDirection.outbound,
  kind: kind,
  mimeType: kind == HermesMediaKind.image ? 'image/png' : 'text/plain',
  displayName: kind == HermesMediaKind.image
      ? 'picture-$index.png'
      : 'notes-$index.txt',
  state: HermesMediaAssetState.ready,
  size: unknownSize ? null : 1024 * (index + 1),
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

/// Hands several files to the composer in one round, exactly as the real
/// picker does: each `use` parks on its own vault hold, and the report lands
/// after the last hand-off.
final class _BatchPicker implements HermesMediaPickerPort {
  _BatchPicker(this.assets, {this.rejected = 0});

  List<HermesStoredMedia> assets;
  int rejected;
  Object? readFailure;
  int picks = 0;
  int reads = 0;

  /// Ids whose hold is still open — the vault cannot collect these. A list,
  /// not a set: the same file offered twice is two independent holds.
  final held = <String>[];

  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    picks++;
    final holds = <Future<void>>[];
    for (final asset in assets) {
      if (!isCurrent()) break;
      final id = asset.version.assetId;
      held.add(id);
      holds.add(use(asset).whenComplete(() => held.remove(id)));
    }
    onReport?.call(
      HermesMediaPickReport(accepted: assets.length, rejected: rejected),
    );
    await Future.wait(holds);
  }

  @override
  Future<Uint8List> readDraftBytes(HermesMediaAssetVersion version) async {
    reads++;
    final failure = readFailure;
    if (failure != null) throw failure;
    return Uint8List.fromList(_onePixelPng);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected picker call');
}

/// A 1x1 opaque PNG, small enough to keep the fixture literal.
final List<int> _onePixelPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmM'
  'IQAAAABJRU5ErkJggg==',
);

Finder _chip(HermesStoredMedia asset) => find.byKey(
  ValueKey(
    'media-draft-remove-${asset.version.assetId}:${asset.version.generation}',
  ),
);

/// The tray's remove chip for [asset], keyed by its vault identity.
Finder _removeChip(HermesStoredMedia asset) => find.byKey(
  ValueKey(
    'media-draft-remove-${asset.version.assetId}:${asset.version.generation}',
  ),
);

void main() {
  setUp(initTestPreferences);

  testWidgets(
    'a declared upload maximum rejects an unknown file size with diagnostics',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final asset = _staged(1, unknownSize: true);
      final picker = _BatchPicker([asset]);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AgentIdentityScope(
              profile: const AgentProfile(
                engine: AgentEngineKind.openclaw,
                state: AgentProfileState.ready,
                capabilities: AgentCapabilities.openclaw,
                maxUploadBytes: 4096,
              ),
              name: 'studio',
              child: HermesChatInput(
                onSend: (_) async {},
                mediaPicker: picker,
                onSendMedia: (_, _) async {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('Attach file'));
      await tester.pumpAndSettle();
      expect(_chip(asset), findsNothing);
      expect(
        logs.any(
          (line) =>
              line.contains('agent_upload_size_unknown') &&
              line.contains('attachment_metadata_invalid'),
        ),
        isTrue,
      );
      expect(picker.held, isEmpty);
    },
  );

  for (final maximum in [2, 3, 4]) {
    testWidgets('agent upload maximum $maximum is enforced at staging', (
      tester,
    ) async {
      final picker = _Picker();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AgentIdentityScope(
              profile: AgentProfile(
                engine: AgentEngineKind.openclaw,
                state: AgentProfileState.ready,
                capabilities: AgentCapabilities.openclaw,
                maxUploadBytes: maximum,
              ),
              name: 'studio',
              child: HermesChatInput(
                onSend: (_) async {},
                mediaPicker: picker,
                onSendMedia: (_, _) async {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('Attach file'));
      await tester.pumpAndSettle();
      expect(_chip(_asset), maximum >= 3 ? findsOneWidget : findsNothing);
      expect(
        logs.any(
          (line) =>
              line.contains('agent_upload_limit') &&
              line.contains('private_file_read_too_large'),
        ),
        maximum < 3,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(picker.held, isFalse);
    });
  }

  testWidgets('a lower live upload maximum blocks an already staged send', (
    tester,
  ) async {
    final maximum = ValueNotifier<int>(4);
    addTearDown(maximum.dispose);
    final picker = _Picker();
    var sends = 0;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: maximum,
            builder: (_, limit, _) => AgentIdentityScope(
              profile: AgentProfile(
                engine: AgentEngineKind.openclaw,
                state: AgentProfileState.ready,
                capabilities: AgentCapabilities.openclaw,
                maxUploadBytes: limit,
              ),
              name: 'studio',
              child: HermesChatInput(
                onSend: (_) async {},
                mediaPicker: picker,
                onSendMedia: (_, _) async {
                  sends++;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.bySemanticsLabel('Attach file'));
    await tester.pumpAndSettle();
    maximum.value = 2;
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
    await tester.pumpAndSettle();
    expect(sends, 0);
    expect(logs.any((line) => line.contains('agent_upload_limit')), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(picker.held, isFalse);
  });

  group('hold-to-record voice', () {
    late _HoldRecorder recorder;
    late List<(HermesStoredMedia, String)> sent;
    late List<Map<String, Object?>> refusals;
    late List<String> logs;

    setUp(() {
      refusals = [];
      logs = [];
      AppLogger.instance.installSessionSink(logs.add);
      AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
        if (event == 'chat.recording_admission.blocked') {
          refusals.add(Map.of(data!));
        }
      });
      recorder = _HoldRecorder();
      sent = <(HermesStoredMedia, String)>[];
    });

    tearDown(() async {
      AppLogger.instance.clearBreadcrumbSink();
      AppLogger.instance.clearSessionSink();
      await recorder.dispose();
    });

    Future<void> showComposer(
      WidgetTester tester, {
      Object? sendScope,
      Object? accountIdentity,
      bool enabled = true,
      bool recorderAvailable = true,
      int? replyId,
      bool Function()? isRouteCurrent,
      HermesMediaPickerPort? picker,
      Future<void> Function(HermesStoredMedia, String)? sendMedia,
    }) => tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatInput(
            key: const ValueKey('voice-composer'),
            onSend: (_) async => fail('Text route used'),
            mediaPicker: picker ?? _Picker(),
            voiceRecorder: recorderAvailable ? recorder : null,
            enabled: enabled,
            accountIdentity: accountIdentity,
            replyTargetLocalMessageId: replyId,
            isRouteCurrent: isRouteCurrent,
            sendScope: sendScope,
            onSendMedia:
                sendMedia ??
                (asset, caption) async {
                  sent.add((asset, caption));
                },
          ),
        ),
      ),
    );

    Finder mic() => find.byTooltip('Record voice');

    Future<TestGesture> beginHold(WidgetTester tester) async {
      final gesture = await tester.startGesture(tester.getCenter(mic()));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await tester.pump();
      await tester.pump();
      return gesture;
    }

    testWidgets('failed start keeps mic unarmed until native cleanup settles', (
      tester,
    ) async {
      recorder.startFails = true;
      recorder.cleanupBarrier = Completer<void>();
      await showComposer(tester);
      final gesture = await beginHold(tester);
      await gesture.up();
      await tester.pump();
      final button = tester.widget<PillIconButton>(
        find.descendant(of: mic(), matching: find.byType(PillIconButton)),
      );
      expect(button.onLongPressStart, isNull);
      expect(recorder.tempHeld, isTrue);
      expect(recorder.records, 1);
      recorder.cleanupBarrier!.complete();
      await tester.pump();
      await tester.pump();
      recorder.startFails = false;
      recorder.cleanupBarrier = null;
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        tester
            .widget<PillIconButton>(
              find.descendant(of: mic(), matching: find.byType(PillIconButton)),
            )
            .onLongPressStart,
        isNotNull,
      );
      final retry = await beginHold(tester);
      expect(recorder.records, 2);
      await retry.up();
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));
      await drainTimers(tester);
    });

    ComposerVoiceAdmissionPort admission(WidgetTester tester) =>
        tester
                .widget<HoldToRecordControl<HermesStoredMedia>>(
                  find.byType(HoldToRecordControl<HermesStoredMedia>),
                )
                .port
            as ComposerVoiceAdmissionPort;

    PillIconButton micButton(WidgetTester tester) => tester.widget(
      find.descendant(of: mic(), matching: find.byType(PillIconButton)),
    );

    void checkLog(String reason) {
      expect(refusals.last['reason'], reason);
      expect(refusals.last['surface'], 'hermes');
      expect(refusals.last.keys, unorderedEquals(['reason', 'surface']));
      final text = jsonEncode(refusals);
      expect(text, isNot(contains(_asset.displayName)));
      expect(text, isNot(contains(_asset.version.assetId)));
      expect(text, isNot(contains(_voiceAsset.displayName)));
      expect(text, isNot(contains('/')));
    }

    testWidgets('review busy mic keeps its label and exposes the wait hint', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        final picker = _PendingPicker();
        await showComposer(tester, picker: picker);
        await tester.tap(find.byTooltip('Attach file'));
        await tester.pump();
        expect(micButton(tester).semanticLabel, 'Record voice');
        final hint = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              widget.properties.hint ==
                  'Still finishing the previous attachment…',
        );
        expect(hint, findsOneWidget);
        final data = tester.getSemantics(hint).getSemanticsData();
        expect(data.label, contains('Record voice'));
        expect(data.hint, 'Still finishing the previous attachment…');
        expect(micButton(tester).onLongPressStart, isNull);
        picker.selection.complete();
        await tester.pump();
        await drainTimers(tester);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('review 3 native throw has one failed log with error type', (
      tester,
    ) async {
      recorder.recordFailure = StateError(
        'private file name /private/take.wav',
      );
      await showComposer(tester);
      final gesture = await beginHold(tester);
      final failures = logs.where(
        (line) => line.contains('chat.recording_start.failed'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('errorType=StateError'));
      expect(failures.single, contains('reason=native_start_failed'));
      expect(failures.single, contains('ERROR'));
      expect(refusals, isEmpty);
      expect(logs.join(), isNot(contains('/private/take.wav')));
      expect(logs.join(), isNot(contains(_voiceAsset.displayName)));
      await gesture.up();
      await drainTimers(tester);
    });

    testWidgets('review 3 failure after capture is a stop failure', (
      tester,
    ) async {
      recorder.importFailure = StateError('private file /private/take.wav');
      await showComposer(tester);
      final gesture = await beginHold(tester);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      final failures = logs.where(
        (line) => line.contains('chat.recording_stop.failed'),
      );
      expect(failures, hasLength(1));
      expect(failures.single, contains('errorType=StateError'));
      expect(failures.single, contains('reason=invalid_state'));
      expect(failures.single, contains('errorCode=operation_invalid_state'));
      expect(refusals, isEmpty);
      expect(logs.join(), isNot(contains('/private/take.wav')));
      expect(recorder.tempHeld, isFalse);
      expect(sent, isEmpty);
      await drainTimers(tester);
    });

    testWidgets('review user cancel during permission has its own reason', (
      tester,
    ) async {
      recorder.permissionBarrier = Completer<bool>();
      await showComposer(tester);
      micButton(tester).onLongPressStart!(const LongPressStartDetails());
      await tester.pump();
      micButton(tester).onLongPressCancel!();
      await tester.pump();
      recorder.permissionBarrier!.complete(true);
      await tester.pump();
      checkLog('user_cancelled');
      expect(refusals, hasLength(1));
      expect(recorder.records, 0);
      expect(sent, isEmpty);
      expect(
        find.text('Recording was interrupted. Please try again.'),
        findsNothing,
      );
      await drainTimers(tester);
    });

    for (final phase in ['starting', 'finishing']) {
      testWidgets('review 3 $phase stall logs once without freeing the vault', (
        tester,
      ) async {
        if (phase == 'starting') {
          recorder.startBarrier = Completer<void>();
        } else {
          recorder.cleanupBarrier = Completer<void>();
        }
        await showComposer(tester);
        micButton(tester).onLongPressStart!(const LongPressStartDetails());
        await tester.pump();
        await tester.pump();
        if (phase == 'finishing') {
          micButton(tester).onLongPressCancel!();
          await tester.pump();
        }
        await tester.pump(InteractionBudgets.storage);
        await tester.pump(InteractionBudgets.storage);
        final stalls = logs.where(
          (line) => line.contains('chat.recording_settlement.timed_out'),
        );
        expect(stalls, hasLength(1));
        expect(stalls.single, contains('phase=$phase'));
        expect(stalls.single, contains('timedOut=true'));
        expect(recorder.tempHeld, isTrue);
        expect(recorder.records, 1);
        expect(sent, isEmpty);
        if (phase == 'starting') {
          micButton(tester).onLongPressCancel!();
          await tester.pump();
          recorder.startBarrier!.complete();
        } else {
          expect(micButton(tester).onLongPressStart, isNull);
          recorder.cleanupBarrier!.complete();
        }
        await tester.pump();
        await tester.pump();
        expect(recorder.tempHeld, isFalse);
        expect(admission(tester).admissionReason, isNull);
        expect(stalls, hasLength(1));
        await drainTimers(tester);
      });
    }

    testWidgets('review 3 a healthy long hold is not a stall', (tester) async {
      await showComposer(tester);
      final gesture = await beginHold(tester);
      await tester.pump(InteractionBudgets.storage * 2);
      expect(
        logs.where(
          (line) => line.contains('chat.recording_settlement.timed_out'),
        ),
        isEmpty,
      );
      expect(recorder.tempHeld, isTrue);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));
      await drainTimers(tester);
    });

    testWidgets('review 1 resume rearms mic after an inactive rebuild', (
      tester,
    ) async {
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      bool current() => binding.lifecycleState == AppLifecycleState.resumed;
      await showComposer(tester, isRouteCurrent: current);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await showComposer(tester, isRouteCurrent: current);
      expect(micButton(tester).onLongPressStart, isNull);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(micButton(tester).onLongPressStart, isNotNull);
      final gesture = await beginHold(tester);
      expect(recorder.records, 1);
      await gesture.up();
      await drainTimers(tester);
    });

    testWidgets('review 2 stale busy tap is safe after picker settles', (
      tester,
    ) async {
      final picker = _PendingPicker();
      await showComposer(tester, picker: picker);
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      final staleTap = micButton(tester).onTap!;
      picker.selection.complete();
      // Let the owner finish without rendering the replacement button.
      for (var i = 0; i < 5; i++) {
        await Future<void>.value();
      }
      expect(admission(tester).admissionReason, isNull);
      staleTap();
      await tester.pump();
      expect(recorder.records, 0);
      expect(refusals, isEmpty);
      expect(micButton(tester).onLongPressStart, isNotNull);
      await drainTimers(tester);
    });

    testWidgets('dismissed picker frees only its gate and voice then starts', (
      tester,
    ) async {
      final picker = _PendingPicker();
      await showComposer(tester, picker: picker);
      final staleStart = micButton(tester).onLongPressStart!;
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      expect(micButton(tester).onLongPressStart, isNull);
      expect(
        admission(tester).admissionReason,
        ComposerVoiceStartReason.mediaBusy,
      );
      staleStart(const LongPressStartDetails());
      await tester.pump();
      expect(recorder.records, 0);
      expect(recorder.permissionChecks, 0);
      expect(
        find.text('Still finishing the previous attachment…'),
        findsOneWidget,
      );
      checkLog('media_busy');
      picker.selection.complete();
      await tester.pump();
      await drainTimers(tester);
      final gesture = await beginHold(tester);
      expect(recorder.records, 1);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));
      await drainTimers(tester);
    });

    testWidgets('late picker cleanup cannot clear cancelled voice ownership', (
      tester,
    ) async {
      final picker = _Picker()..cleanupBarrier = Completer<void>();
      await showComposer(tester, picker: picker);
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      await tester.tap(_removeChip(_asset));
      await tester.pumpAndSettle();
      recorder.cleanupBarrier = Completer<void>();
      final gesture = await beginHold(tester);
      await gesture.moveBy(const Offset(-100, 0));
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(recorder.tempHeld, isTrue);
      expect(
        admission(tester).admissionReason,
        ComposerVoiceStartReason.cleanupPending,
      );
      picker.cleanupBarrier!.complete();
      await tester.pump();
      expect(micButton(tester).onLongPressStart, isNull);
      expect(
        admission(tester).admissionReason,
        ComposerVoiceStartReason.cleanupPending,
      );
      await tester.tap(mic());
      await tester.pump();
      checkLog('cleanup_pending');
      expect(recorder.records, 1);
      recorder.cleanupBarrier!.complete();
      await tester.pump();
      await tester.pump();
      recorder.cleanupBarrier = null;
      await drainTimers(tester);
      final retry = await beginHold(tester);
      expect(recorder.records, 2);
      await retry.up();
      await tester.pump();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('subscription cleanup error cannot strand the voice gate', (
      tester,
    ) async {
      recorder.cancelSubscriptionFails = true;
      await showComposer(tester);
      final gesture = await beginHold(tester);
      await gesture.moveBy(const Offset(-100, 0));
      await gesture.up();
      await tester.pump();
      await tester.pump();
      final cleanup = logs.where(
        (line) => line.contains('chat.recording_subscription_cleanup.degraded'),
      );
      expect(cleanup, hasLength(1));
      expect(cleanup.single, contains('reason=cleanup_pending'));
      expect(cleanup.single, contains('errorType=StateError'));
      expect(recorder.tempHeld, isFalse);
      expect(admission(tester).admissionReason, isNull);
      final retry = await beginHold(tester);
      expect(recorder.records, 2);
      await retry.up();
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));
      await drainTimers(tester);
    });

    for (final reason in [
      ComposerVoiceStartReason.disabled,
      ComposerVoiceStartReason.recorderMissing,
      ComposerVoiceStartReason.replySelected,
      ComposerVoiceStartReason.ownerStale,
      ComposerVoiceStartReason.draftsPresent,
    ]) {
      testWidgets('admission gate ${reason.token} gives its own reason', (
        tester,
      ) async {
        await showComposer(tester);
        final staleStart = micButton(tester).onLongPressStart!;
        if (reason == ComposerVoiceStartReason.draftsPresent) {
          await tester.tap(find.byTooltip('Attach file'));
          await tester.pump();
        } else {
          await showComposer(
            tester,
            enabled: reason != ComposerVoiceStartReason.disabled,
            recorderAvailable:
                reason != ComposerVoiceStartReason.recorderMissing,
            replyId: reason == ComposerVoiceStartReason.replySelected
                ? 7
                : null,
            isRouteCurrent: () => reason != ComposerVoiceStartReason.ownerStale,
          );
        }
        expect(admission(tester).admissionReason, reason);
        staleStart(const LongPressStartDetails());
        await tester.pump();
        final l10n = AppLocalizations.of(
          tester.element(find.byType(HermesChatInput)),
        )!;
        expect(
          find.text(admission(tester).refusalMessage(reason, l10n)),
          findsWidgets,
        );
        checkLog(reason.token);
        expect(recorder.records, 0);
        expect(recorder.permissionChecks, 0);
        expect(sent, isEmpty);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      });
    }

    for (final platform in [
      TargetPlatform.android,
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ]) {
      for (final timedOut in [false, true]) {
        testWidgets(
          'failed voice queue logs and releases its hold, timedOut=$timedOut, platform=$platform',
          (tester) async {
            debugDefaultTargetPlatformOverride = platform;
            try {
              final queue = Completer<void>();
              await showComposer(tester, sendMedia: (_, _) => queue.future);
              final staleStart = micButton(tester).onLongPressStart!;
              final gesture = await beginHold(tester);
              await gesture.up();
              await tester.pump();
              await tester.pump();
              expect(recorder.tempHeld, isTrue);
              expect(
                admission(tester).admissionReason,
                ComposerVoiceStartReason.sending,
              );
              staleStart(const LongPressStartDetails());
              await tester.pump();
              checkLog('sending');
              expect(recorder.records, 1);
              queue.completeError(
                timedOut
                    ? TimeoutException('private queue detail')
                    : StateError('private queue detail'),
              );
              await tester.pump();
              await tester.pump();
              final failure = logs.where(
                (line) => line.contains(
                  timedOut
                      ? 'event=ui.hermes_chat_action.timed_out'
                      : 'event=ui.hermes_chat_action.failed',
                ),
              );
              expect(failure, hasLength(1));
              expect(failure.single, contains('operation=send_voice'));
              expect(
                failure.single,
                contains(
                  timedOut
                      ? 'errorCode=operation_timed_out'
                      : 'errorCode=operation_invalid_state',
                ),
              );
              expect(
                failure.single,
                contains(
                  timedOut
                      ? 'failureCategory=TimeoutException'
                      : 'failureCategory=StateError',
                ),
              );
              expect(failure.single, contains('elapsedMs='));
              expect(
                logs.join(),
                contains('event=ui.hermes_chat_action.started'),
              );
              expect(logs.join(), isNot(contains('private queue detail')));
              expect(recorder.tempHeld, isFalse);
              expect(admission(tester).admissionReason, isNull);
              await showComposer(tester);
              await drainTimers(tester);
              final retry = await beginHold(tester);
              await retry.up();
              await tester.pump();
              await tester.pump();
              expect(sent, hasLength(1));
              await drainTimers(tester);
            } finally {
              debugDefaultTargetPlatformOverride = null;
            }
          },
        );
      }
    }

    testWidgets('closed vault refuses without claiming a capture', (
      tester,
    ) async {
      recorder.recordFailure = const LocalDataWorkAdmissionException();
      await showComposer(tester);
      final gesture = await beginHold(tester);
      checkLog('vault_admission_closed');
      expect(
        find.text(
          'Hermes media is still busy. Fully close and reopen the app.',
        ),
        findsNothing,
      );
      expect(refusals, hasLength(1));
      expect(sent, isEmpty);
      expect(recorder.tempHeld, isFalse);
      expect(admission(tester).admissionReason, isNull);
      await gesture.up();
      await drainTimers(tester);
    });

    testWidgets('held media owner gives one restart refusal for voice', (
      tester,
    ) async {
      recorder.recordFailure = OwnedFileLockBusy();
      await showComposer(tester);
      final gesture = await beginHold(tester);
      checkLog('media_owner_busy');
      expect(refusals, hasLength(1));
      expect(
        find.text(
          'Hermes media is still busy. Fully close and reopen the app.',
        ),
        findsOneWidget,
      );
      expect(
        logs.where(
          (line) => line.contains('event=chat.recording_start.failed'),
        ),
        isEmpty,
      );
      expect(recorder.tempHeld, isFalse);
      expect(sent, isEmpty);
      await gesture.up();
      await drainTimers(tester);
    });

    testWidgets('held media owner gives one restart message for attach', (
      tester,
    ) async {
      await showComposer(tester, picker: _BusyPicker());
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      await tester.pump();
      expect(
        find.text(
          'Hermes media is still busy. Fully close and reopen the app.',
        ),
        findsOneWidget,
      );
      expect(
        logs.where((line) => line.contains('reason=media_owner_busy')),
        hasLength(1),
      );
      await drainTimers(tester);
    });

    for (final boundary in ['account', 'route', 'restore']) {
      testWidgets(
        '$boundary change during permission never captures or sends',
        (tester) async {
          final account = Object();
          var routeCurrent = true;
          recorder.permissionBarrier = Completer<bool>();
          await showComposer(
            tester,
            accountIdentity: account,
            isRouteCurrent: () => routeCurrent,
          );
          final gesture = await beginHold(tester);
          expect(recorder.records, 0);
          if (boundary == 'route') routeCurrent = false;
          await showComposer(
            tester,
            accountIdentity: boundary == 'account' ? Object() : account,
            enabled: boundary != 'restore',
            isRouteCurrent: () => routeCurrent,
          );
          recorder.permissionBarrier!.complete(true);
          await tester.pump();
          await tester.pump();
          expect(recorder.records, 0);
          expect(sent, isEmpty);
          checkLog('owner_stale');
          await gesture.up();
          await drainTimers(tester);
        },
      );
    }

    testWidgets('pushing a route during permission never captures', (
      tester,
    ) async {
      recorder.permissionBarrier = Completer<bool>();
      await showComposer(tester);
      final gesture = await beginHold(tester);
      final navigator = Navigator.of(
        tester.element(find.byType(HermesChatInput)),
      );
      unawaited(
        navigator.push(
          MaterialPageRoute<void>(builder: (_) => const Scaffold()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      recorder.permissionBarrier!.complete(true);
      await tester.pump();
      await tester.pump();
      expect(recorder.records, 0);
      expect(sent, isEmpty);
      checkLog('owner_stale');
      await gesture.up();
      navigator.pop();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets(
      'cancel during native start resets while keeping the vault hold',
      (tester) async {
        recorder.startBarrier = Completer<void>();
        recorder.cleanupBarrier = Completer<void>();
        await showComposer(tester);
        final start = micButton(tester).onLongPressStart!;
        start(const LongPressStartDetails());
        await tester.pump();
        micButton(tester).onLongPressCancel!();
        await tester.pump();
        expect(micButton(tester).onLongPressStart, isNull);
        expect(recorder.tempHeld, isTrue);
        recorder.startBarrier!.complete();
        await tester.pump();
        expect(recorder.tempHeld, isTrue);
        expect(sent, isEmpty);
        recorder.cleanupBarrier!.complete();
        await tester.pump();
        await tester.pump();
        recorder.startBarrier = null;
        recorder.cleanupBarrier = null;
        expect(admission(tester).admissionReason, isNull);
        final retry = await beginHold(tester);
        expect(recorder.records, 2);
        await retry.up();
        await tester.pump();
        await tester.pump();
        await drainTimers(tester);
      },
    );

    testWidgets('late permission error cannot reset a newer hold', (
      tester,
    ) async {
      final permission = Completer<bool>();
      recorder.permissionBarrier = permission;
      await showComposer(tester);
      final start = micButton(tester).onLongPressStart!;
      start(const LongPressStartDetails());
      await tester.pump();
      micButton(tester).onLongPressCancel!();
      await tester.pump();
      recorder.permissionBarrier = null;
      final retry = await beginHold(tester);
      expect(recorder.records, 1);
      permission.completeError(StateError('Synthetic late permission failure'));
      await tester.pump();
      expect(find.text('Slide left to cancel'), findsOneWidget);
      expect(refusals, isEmpty);
      final failure = logs.where(
        (line) => line.contains('chat.recording_start.failed'),
      );
      expect(failure, hasLength(1));
      expect(failure.single, contains('errorType=StateError'));
      await retry.up();
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));
      await drainTimers(tester);
    });

    testWidgets('a tap explains the gesture and records nothing', (
      tester,
    ) async {
      await showComposer(tester);
      await tester.tap(mic());
      await tester.pump();

      expect(find.text('Hold to record voice message'), findsOneWidget);
      expect(recorder.records, 0);
      expect(recorder.permissionChecks, 0);
      expect(sent, isEmpty);
      await drainTimers(tester);
    });

    testWidgets('a hold starts one take and shows the shared overlay', (
      tester,
    ) async {
      await showComposer(tester);
      final gesture = await beginHold(tester);

      expect(recorder.records, 1);
      expect(find.text('Slide left to cancel'), findsOneWidget);
      expect(find.text('00:00'), findsOneWidget);
      expect(find.byType(WaveformIndicator), findsOneWidget);
      // The replaced banner and its Stop/Cancel buttons are gone.
      expect(find.text('Recording (60-second limit)'), findsNothing);
      expect(find.text('Stop'), findsNothing);

      await tester.pump(const Duration(seconds: 1));
      expect(find.text('00:01'), findsOneWidget);

      recorder.emitAmplitude(0.8);
      await tester.pump();
      expect(
        tester
            .widget<WaveformIndicator>(find.byType(WaveformIndicator))
            .amplitude,
        0.8,
        reason: 'the vault recorder drives the shared waveform',
      );

      await gesture.up();
      await tester.pump();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('a release sends the voice message at once', (tester) async {
      await showComposer(tester);
      final gesture = await beginHold(tester);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(recorder.stops, 1);
      expect(recorder.cancels, 0);
      expect(sent, hasLength(1));
      expect(sent.single.$1.kind, HermesMediaKind.voice);
      expect(sent.single.$2, isEmpty);
      // Sent outright: no draft row is left for the user to confirm.
      expect(find.text(_voiceAsset.displayName), findsNothing);
      expect(recorder.tempHeld, isFalse);
      await drainTimers(tester);
    });

    testWidgets('sliding past the threshold discards the take', (tester) async {
      await showComposer(tester);
      final gesture = await beginHold(tester);
      await gesture.moveBy(const Offset(-100, 0));
      await tester.pump();

      expect(find.text('Release to cancel'), findsOneWidget);

      await gesture.up();
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(recorder.cancels, 1);
      expect(recorder.stops, 0);
      expect(sent, isEmpty);
      expect(
        recorder.tempHeld,
        isFalse,
        reason: 'a discarded take leaves no plaintext behind',
      );
      expect(find.text(_voiceAsset.displayName), findsNothing);
      await drainTimers(tester);
    });

    testWidgets('the 60-second ceiling stops and sends', (tester) async {
      await showComposer(tester);
      final gesture = await beginHold(tester);
      for (var second = 0; second < 59; second++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(recorder.stops, 0);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      await tester.pump();

      expect(recorder.stops, 1);
      expect(sent, hasLength(1));
      expect(sent.single.$2, isEmpty);

      await gesture.up();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('a denied microphone reports and never records', (
      tester,
    ) async {
      recorder.granted = false;
      await showComposer(tester);
      final gesture = await beginHold(tester);

      expect(find.text('Microphone permission denied'), findsOneWidget);
      expect(recorder.records, 0);
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(sent, isEmpty);
      checkLog('permission_denied');

      await gesture.up();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('scope change resets the overlay before native release', (
      tester,
    ) async {
      recorder.cleanupBarrier = Completer<void>();
      await showComposer(tester, sendScope: Object());
      final gesture = await beginHold(tester);
      expect(find.text('Slide left to cancel'), findsOneWidget);
      await showComposer(tester, sendScope: Object());
      await tester.pump();
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(micButton(tester).onLongPressStart, isNull);
      expect(recorder.tempHeld, isTrue);
      expect(sent, isEmpty);
      await gesture.up();
      recorder.cleanupBarrier!.complete();
      await tester.pump();
      await tester.pump();
      recorder.cleanupBarrier = null;
      expect(admission(tester).admissionReason, isNull);
      await drainTimers(tester);
      final retry = await beginHold(tester);
      expect(recorder.records, 2);
      await retry.up();
      await tester.pump();
      await tester.pump();
      expect(sent, hasLength(1));
      await drainTimers(tester);
    });

    testWidgets('a scope change mid-hold cancels and sends nothing', (
      tester,
    ) async {
      final first = Object();
      await showComposer(tester, sendScope: first);
      final gesture = await beginHold(tester);
      expect(find.text('Slide left to cancel'), findsOneWidget);

      await showComposer(tester, sendScope: Object());
      await tester.pump();
      await tester.pump();

      expect(recorder.cancels, 1);
      expect(recorder.tempHeld, isFalse);
      expect(sent, isEmpty);
      expect(find.text('Slide left to cancel'), findsNothing);

      await gesture.up();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('a result that arrives after the scope moved is discarded', (
      tester,
    ) async {
      recorder.importBarrier = Completer<void>();
      await showComposer(tester, sendScope: Object());
      final gesture = await beginHold(tester);
      await gesture.up();
      await tester.pump();
      await tester.pump();

      expect(recorder.stops, 1);
      expect(sent, isEmpty);

      await showComposer(tester, sendScope: Object());
      await tester.pump();
      recorder.importBarrier!.complete();
      await tester.pump();
      await tester.pump();

      expect(sent, isEmpty, reason: 'a stale take must never be queued');
      expect(recorder.tempHeld, isFalse);
      expect(find.text(_voiceAsset.displayName), findsNothing);
      await drainTimers(tester);
    });

    testWidgets('a native interruption mid-hold ends the take cleanly', (
      tester,
    ) async {
      await showComposer(tester);
      final gesture = await beginHold(tester);

      recorder.interrupt();
      await tester.pump();
      await tester.pump();

      expect(
        find.text('Recording was interrupted. Please try again.'),
        findsOneWidget,
      );
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(sent, isEmpty);
      expect(recorder.tempHeld, isFalse);

      await gesture.up();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('a recorder that refuses to start reports and cleans up', (
      tester,
    ) async {
      recorder.startFails = true;
      await showComposer(tester);
      final gesture = await beginHold(tester);

      expect(recorder.records, 1);
      expect(refusals, isEmpty);
      final failure = logs.where(
        (line) => line.contains('chat.recording_start.failed'),
      );
      expect(failure, hasLength(1));
      expect(failure.single, contains('reason=native_start_failed'));
      expect(
        find.text('Recording could not start. Please try again.'),
        findsOneWidget,
      );
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(sent, isEmpty);
      expect(recorder.tempHeld, isFalse);

      await gesture.up();
      await tester.pump();
      await drainTimers(tester);
    });

    testWidgets('a disabled composer never arms the hold', (tester) async {
      await showComposer(tester, enabled: false);
      final button = tester.widget<PillIconButton>(
        find.descendant(of: mic(), matching: find.byType(PillIconButton)),
      );
      expect(button.onLongPressStart, isNull);
      expect(button.onTap, isNotNull);
      await tester.tap(mic());
      await tester.pump();
      final l10n = AppLocalizations.of(
        tester.element(find.byType(HermesChatInput)),
      )!;
      expect(find.text(l10n.agentProblemUnavailable('Hermes')), findsOneWidget);
      expect(logs.join(), contains('event=chat.recording_admission.blocked'));
      expect(logs.join(), contains('reason=disabled'));
      expect(recorder.records, 0);
      await drainTimers(tester);
    });
  });
  testWidgets(
    'empty-caption file sends once and retains draft until queue settles',
    (tester) async {
      final picker = _Picker();
      final queued = Completer<void>();
      var sends = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HermesChatInput(
              onSend: (_) async => fail('Text route used'),
              mediaPicker: picker,
              onSendMedia: (asset, caption) async {
                expect(asset, same(_asset));
                expect(caption, isEmpty);
                sends++;
                await queued.future;
              },
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      expect(_removeChip(_asset), findsOneWidget);
      expect(picker.held, isTrue);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pump();
      expect(sends, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(
        picker.held,
        isTrue,
        reason: 'Route disposal cannot release a pending SQL queue',
      );
      queued.complete();
      await tester.pump();
      await tester.pump();
      expect(picker.held, isFalse);
    },
  );

  testWidgets('discard creates no message and releases the selected file', (
    tester,
  ) async {
    final picker = _Picker();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatInput(
            onSend: (_) async => fail('Text route used'),
            mediaPicker: picker,
            onSendMedia: (_, _) async => fail('Cancelled file sent'),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Attach file'));
    await tester.pump();
    await tester.tap(_removeChip(_asset));
    await tester.pump();
    expect(picker.held, isFalse);
    expect(_removeChip(_asset), findsNothing);
  });

  for (final staleCallback in [false, true]) {
    testWidgets(
      'voice cannot replace selected text reply, stale callback=$staleCallback',
      (tester) async {
        final picker = _Picker();
        final recorder = _Recorder();
        var mediaSends = 0;
        var textSends = 0;
        var replyCancellations = 0;
        Future<void> showComposer(int? replyId) => tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesChatInput(
                key: const ValueKey('reply-composer'),
                mediaPicker: picker,
                voiceRecorder: recorder,
                replyTargetLocalMessageId: replyId,
                onCancelReply: () => replyCancellations++,
                onSend: (text) async {
                  expect(text, 'Keep this reply');
                  expect(replyId, 7);
                  textSends++;
                },
                onSendMedia: (_, _) async => mediaSends++,
              ),
            ),
          ),
        );
        PillIconButton microphoneGesture() => tester.widget<PillIconButton>(
          find.descendant(
            of: find.byTooltip('Record voice'),
            matching: find.byType(PillIconButton),
          ),
        );
        GestureLongPressStartCallback? oldCallback;
        if (staleCallback) {
          await showComposer(null);
          oldCallback = microphoneGesture().onLongPressStart;
          expect(oldCallback, isNotNull);
        }
        await showComposer(7);
        if (staleCallback) {
          oldCallback!(const LongPressStartDetails());
        } else {
          expect(microphoneGesture().onLongPressStart, isNull);
          await tester.longPress(find.byTooltip('Record voice'));
        }
        await tester.pump();
        expect(recorder.recordings, 0);
        expect(picker.picks, 0);
        expect(_removeChip(_asset), findsNothing);
        expect(
          tester
              .widget<HermesChatInput>(find.byType(HermesChatInput))
              .replyTargetLocalMessageId,
          7,
        );
        await tester.enterText(find.byType(TextField), 'Keep this reply');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
        await tester.pump();
        expect(textSends, 1);
        expect(mediaSends, 0);
        expect(replyCancellations, 0);
      },
    );
  }

  for (final dark in [false, true]) {
    testWidgets('media composer wraps at 200 percent text, dark=$dark', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(412, 892);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Theme(
            data: dark ? ThemeData.dark() : ThemeData.light(),
            child: MediaQuery(
              data: const MediaQueryData(
                textScaler: TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: Scaffold(
                body: HermesChatInput(
                  onSend: (_) async {},
                  mediaPicker: _Picker(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      final button = _removeChip(_asset);
      expect(tester.getSize(button).width, greaterThanOrEqualTo(44));
      expect(tester.getSize(button).height, greaterThanOrEqualTo(44));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  group('staged attachments', () {
    late List<(HermesStoredMedia, String)> sent;

    setUp(() => sent = <(HermesStoredMedia, String)>[]);

    Future<void> showComposer(
      WidgetTester tester, {
      required HermesMediaPickerPort picker,
      Object? sendScope,
      bool Function()? isRouteCurrent,
      Future<void> Function(HermesStoredMedia, String)? onSendMedia,
    }) => tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatInput(
            key: const ValueKey('batch-composer'),
            onSend: (_) async => fail('Text route used'),
            mediaPicker: picker,
            sendScope: sendScope,
            isRouteCurrent: isRouteCurrent,
            onSendMedia:
                onSendMedia ??
                (asset, caption) async => sent.add((asset, caption)),
          ),
        ),
      ),
    );

    Future<void> attach(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pump();
      await tester.pump();
    }

    testWidgets('three picked files become three tiles in pick order', (
      tester,
    ) async {
      final picker = _BatchPicker([
        _staged(1, kind: HermesMediaKind.image),
        _staged(2),
        _staged(3),
      ]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      expect(find.byType(Image), findsOneWidget, reason: 'the picture tile');
      expect(find.text('TXT'), findsNWidgets(2));
      expect(find.text('3.0 KB'), findsOneWidget);
      final xs = [
        for (final index in [1, 2, 3])
          tester
              .getTopLeft(
                _chip(
                  _staged(
                    index,
                    kind: index == 1
                        ? HermesMediaKind.image
                        : HermesMediaKind.document,
                  ),
                ),
              )
              .dx,
      ];
      expect(xs[0], lessThan(xs[1]));
      expect(xs[1], lessThan(xs[2]));
      expect(find.text('3'), findsOneWidget, reason: 'the "+" count badge');
    });

    testWidgets('a refused file is reported once and never blocks the rest', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1), _staged(2)], rejected: 1);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      expect(_chip(_staged(1)), findsOneWidget);
      expect(_chip(_staged(2)), findsOneWidget);
      expect(find.text('Some files were skipped.'), findsOneWidget);
    });

    testWidgets('picking again appends, drops a duplicate and holds the cap', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final picker = _BatchPicker([_staged(1), _staged(2)]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      // The same file twice plus eight more: two are already staged, so the
      // duplicate and everything past the cap of ten are refused together.
      picker.assets = [_staged(2), for (var i = 3; i <= 12; i++) _staged(i)];
      await attach(tester);
      await tester.pumpAndSettle();

      expect(picker.picks, 2);
      expect(
        tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts,
        hasLength(hermesMediaDraftsMaximum),
      );
      expect(find.text('Some files were skipped.'), findsOneWidget);
      expect(logs.join(), contains('event=ui.hermes_attachment.blocked'));
      expect(logs.join(), contains('reason=duplicate'));
      expect(logs.join(), contains('reason=draft_limit'));
      expect(
        picker.held,
        hasLength(hermesMediaDraftsMaximum),
        reason: 'a refused file is handed straight back to the vault',
      );
    });

    testWidgets('removing one draft releases only that file', (tester) async {
      final picker = _BatchPicker([_staged(1), _staged(2), _staged(3)]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();
      expect(picker.held, hasLength(3));

      await tester.tap(_chip(_staged(2)));
      await tester.pump();
      await tester.pump();

      expect(_chip(_staged(2)), findsNothing);
      expect(_chip(_staged(1)), findsOneWidget);
      expect(_chip(_staged(3)), findsOneWidget);
      expect(picker.held, [
        _staged(1).version.assetId,
        _staged(3).version.assetId,
      ]);
      expect(sent, isEmpty);
    });

    testWidgets('a tap across frames removes the draft it started on', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1), _staged(2)]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      final gesture = await tester.startGesture(
        tester.getCenter(_chip(_staged(1))),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(_chip(_staged(1)), findsNothing);
      expect(_chip(_staged(2)), findsOneWidget);
    });

    testWidgets('a batch sends one message per file, captioning the first', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1), _staged(2), _staged(3)]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Look at these');
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pumpAndSettle();

      expect(sent.map((item) => item.$1.displayName), [
        'notes-1.txt',
        'notes-2.txt',
        'notes-3.txt',
      ]);
      expect(sent.map((item) => item.$2), ['Look at these', '', '']);
      expect(
        tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts,
        isEmpty,
      );
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(picker.held, isEmpty, reason: 'every queued file is released');
    });

    for (final platform in [
      TargetPlatform.android,
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ]) {
      for (final timedOut in [false, true]) {
        testWidgets(
          'batch failure logs and keeps the rest staged, timedOut=$timedOut, platform=$platform',
          (tester) async {
            debugDefaultTargetPlatformOverride = platform;
            try {
              final logs = <String>[];
              AppLogger.instance.installSessionSink(logs.add);
              addTearDown(AppLogger.instance.clearSessionSink);
              final picker = _BatchPicker([_staged(1), _staged(2), _staged(3)]);
              await showComposer(
                tester,
                picker: picker,
                onSendMedia: (asset, caption) async {
                  sent.add((asset, caption));
                  if (asset.displayName == 'notes-2.txt') {
                    throw timedOut
                        ? TimeoutException('private queue detail')
                        : StateError('private queue detail');
                  }
                },
              );
              await attach(tester);
              await tester.pumpAndSettle();
              await tester.enterText(find.byType(TextField), 'Look at these');
              await tester.pump();

              await tester.tap(
                find.byKey(const ValueKey('hermes-send-button')),
              );
              await tester.pumpAndSettle();

              expect(
                sent.map((item) => item.$1.displayName),
                ['notes-1.txt', 'notes-2.txt'],
                reason: 'the third is never attempted',
              );
              expect(_chip(_staged(1)), findsNothing);
              expect(_chip(_staged(2)), findsOneWidget);
              expect(_chip(_staged(3)), findsOneWidget);
              expect(
                tester
                    .widget<TextField>(find.byType(TextField))
                    .controller!
                    .text,
                isEmpty,
                reason: 'the first message carried the caption and was queued',
              );
              final failure = logs.where(
                (line) => line.contains(
                  timedOut
                      ? 'event=ui.hermes_chat_action.timed_out'
                      : 'event=ui.hermes_chat_action.failed',
                ),
              );
              expect(failure, hasLength(1));
              expect(failure.single, contains('operation=send_media'));
              expect(
                failure.single,
                contains(
                  timedOut
                      ? 'errorCode=operation_timed_out'
                      : 'errorCode=operation_invalid_state',
                ),
              );
              expect(
                failure.single,
                contains(
                  timedOut
                      ? 'failureCategory=TimeoutException'
                      : 'failureCategory=StateError',
                ),
              );
              expect(failure.single, contains('elapsedMs='));
              expect(
                logs.where(
                  (line) =>
                      line.contains('event=ui.hermes_chat_action.started'),
                ),
                hasLength(2),
              );
              expect(
                logs.where(
                  (line) => line.contains('event=ui.hermes_chat_action.ok'),
                ),
                hasLength(1),
              );
              expect(logs.join(), isNot(contains('private queue detail')));
              expect(logs.join(), isNot(contains('notes-2.txt')));
              expect(find.text('Failed to send'), findsOneWidget);
              expect(picker.held, hasLength(2));
            } finally {
              debugDefaultTargetPlatformOverride = null;
            }
          },
        );
      }
    }

    testWidgets('a scope change releases every staged file and sends nothing', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1), _staged(2)]);
      await showComposer(tester, picker: picker, sendScope: Object());
      await attach(tester);
      await tester.pumpAndSettle();
      expect(picker.held, hasLength(2));

      picker.assets = const [];
      await showComposer(tester, picker: picker, sendScope: Object());
      await tester.pumpAndSettle();

      expect(
        tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts,
        isEmpty,
      );
      expect(picker.held, isEmpty, reason: 'no orphan encrypted file');
      expect(sent, isEmpty);
    });

    testWidgets('leaving the route mid-batch stops the remaining files', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1), _staged(2), _staged(3)]);
      var routeCurrent = true;
      await showComposer(
        tester,
        picker: picker,
        isRouteCurrent: () => routeCurrent,
        onSendMedia: (asset, caption) async {
          sent.add((asset, caption));
          if (asset.displayName == 'notes-1.txt') routeCurrent = false;
        },
      );
      await attach(tester);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pumpAndSettle();

      expect(sent.map((item) => item.$1.displayName), ['notes-1.txt']);
      expect(picker.held, hasLength(2), reason: 'the unsent files stay staged');
    });

    testWidgets('navigating away releases every staged file', (tester) async {
      final picker = _BatchPicker([_staged(1), _staged(2)]);
      final navigator = GlobalKey<NavigatorState>();
      // Its own MaterialApp: this is the one test that needs a second route
      // pushed over the composer, which the shared harness cannot express.
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: AppTheme.light,
            navigatorKey: navigator,
            home: Scaffold(
              body: HermesChatInput(
                onSend: (_) async => fail('Text route used'),
                mediaPicker: picker,
                onSendMedia: (asset, caption) async =>
                    sent.add((asset, caption)),
              ),
            ),
          ),
        ),
      );
      await attach(tester);
      await tester.pumpAndSettle();
      expect(picker.held, hasLength(2));

      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => const Scaffold()),
        ),
      );
      await tester.pumpAndSettle();

      expect(picker.held, isEmpty, reason: 'no orphan encrypted file');
      expect(sent, isEmpty);
    });

    testWidgets('a picture draft decodes through the vault read, bounded', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1, kind: HermesMediaKind.image)]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      expect(picker.reads, 1);
      final image = tester.widget<Image>(find.byType(Image));
      expect(image.image, isA<ResizeImage>());
      final resized = image.image as ResizeImage;
      expect(
        resized.width,
        (mediaDraftTileExtent * tester.view.devicePixelRatio).round(),
      );
      expect(resized.height, isNull);
      expect(resized.allowUpscaling, isFalse);

      await tester.tap(_chip(_staged(1, kind: HermesMediaKind.image)));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      expect(picker.held, isEmpty);
    });

    testWidgets('a thumbnail that cannot be read stays a quiet kind icon', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1, kind: HermesMediaKind.image)])
        ..readFailure = const HermesMediaUnavailableException();
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      expect(picker.reads, 1);
      expect(find.byType(Image), findsNothing);
      expect(find.text('PNG'), findsOneWidget);
      expect(find.text('Some files were skipped.'), findsNothing);
      expect(
        find.text('The file could not be prepared. Try again.'),
        findsNothing,
      );
      expect(_chip(_staged(1, kind: HermesMediaKind.image)), findsOneWidget);
    });

    testWidgets('a document draft never reads plaintext for a preview', (
      tester,
    ) async {
      final picker = _BatchPicker([_staged(1)]);
      await showComposer(tester, picker: picker);
      await attach(tester);
      await tester.pumpAndSettle();

      expect(picker.reads, 0);
    });
  });
}

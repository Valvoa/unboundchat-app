// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/e2e/presentation/hermes_transport_indicator.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';

import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import 'p1/engine_picker_transaction_test.dart' as picker_flow;

const _voice = HermesStoredMedia(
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

final class _Picker implements HermesMediaPickerPort {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected picker call');
}

final class _Recorder implements HermesVoiceRecorderPort {
  Completer<bool>? _choice;
  final released = Completer<void>();
  int records = 0;
  int holds = 0;
  @override
  Future<bool> hasPermission() async => true;
  @override
  Stream<double> get amplitudeChanges => const Stream.empty();
  @override
  void stop() => _finish(true);
  @override
  void cancel() => _finish(false);
  void _finish(bool send) {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(send);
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
    holds++;
    final choice = _choice = Completer<bool>();
    onState(HermesVoiceState.recording);
    try {
      if (await choice.future && isCurrent()) await use(_voice);
    } finally {
      await released.future;
      holds--;
      _choice = null;
      onState(HermesVoiceState.idle);
    }
  }
}

void main() {
  setUp(initTestPreferences);

  for (final failFirst in [false, true]) {
    testWidgets(
      'New chat → Hermes offers voice as first message; failure=$failFirst',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final recorder = _Recorder();
        final picker = _Picker();
        final admission = Completer<void>();
        final calls = <(int?, HermesStoredMedia?, String)>[];
        final mounted = await picker_flow.mount(
          tester,
          picker_flow.Engines(unsaved: true),
          overrides: [
            hermesHeaderModeProvider(
              picker_flow.home.gatewayId,
            ).overrideWithValue((mode: 'simple', reason: null)),
            hermesMediaPickerProvider.overrideWithValue(picker),
            hermesVoiceRecorderProvider.overrideWithValue(recorder),
            hermesDraftMessageSenderProvider.overrideWithValue((
              container,
              gateway,
              id,
              asset,
              caption,
              current,
            ) async {
              expect(gateway, picker_flow.home.gatewayId);
              expect(current(), isTrue);
              calls.add((id, asset, caption));
              if (calls.length == 1) {
                await admission.future;
                if (failFirst) throw StateError('synthetic_voice_refusal');
              }
              return 99;
            }),
          ],
        );
        await tester.tap(find.text('Agents').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Home agent'));
        await tester.pumpAndSettle();
        final input = tester.widget<HermesChatInput>(
          find.byType(HermesChatInput),
        );
        expect(
          tester
              .widget<HermesChatHeader>(find.byType(HermesChatHeader))
              .modeLabel,
          'Simple mode',
        );
        expect(input.mediaPicker, same(picker));
        expect(find.byTooltip('Record voice'), findsOneWidget);
        expect(input.voiceRecorder, same(recorder));
        expect(calls, isEmpty);
        expect(
          tester
              .widget<EditableText>(find.byType(EditableText))
              .controller
              .text,
          isEmpty,
        );

        Future<void> record() async {
          final hold = await tester.startGesture(
            tester.getCenter(find.byKey(const ValueKey('hermes-send-button'))),
          );
          await tester.pump(
            kLongPressTimeout + const Duration(milliseconds: 100),
          );
          await tester.pump();
          await hold.up();
          await tester.pump();
        }

        await record();
        expect(recorder.records, 1);
        expect(calls.single, (null, _voice, ''));
        expect(
          recorder.holds,
          1,
          reason: 'retain the vault hold until admission settles',
        );
        expect(
          mounted.router.routeInformationProvider.value.uri.path,
          '/chat/new',
        );
        admission.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(recorder.holds, 1);
        expect(
          find.text('Chat 99'),
          findsNothing,
          reason: 'navigation must join actual recorder/vault release',
        );
        recorder.released.complete();
        await tester.pumpAndSettle();
        expect(recorder.holds, 0);
        if (failFirst) {
          // A refused first voice send must not strand a draft or hide the mic.
          expect(find.byTooltip('Record voice'), findsOneWidget);
          expect(find.text('Chat 99'), findsNothing);
          expect(logs.join(), contains('event=chat.agent_creation.failed'));
          expect(logs.join(), contains('errorCode=agent_chat_creation_failed'));
          expect(logs.join(), contains('event=ui.hermes_chat_action.failed'));
          await tester.pump(const Duration(seconds: 5));
          await record();
          await tester.pumpAndSettle();
          expect(calls, [(null, _voice, ''), (null, _voice, '')]);
        }
        expect(find.text('Chat 99'), findsOneWidget);
        expect(logs.join(), contains('event=chat.agent_creation.ok'));
        expect(recorder.holds, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        mounted.router.dispose();
        mounted.scope.dispose();
      },
    );
  }
}

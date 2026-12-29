// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/composer/media_draft_tray.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';

HermesStoredMedia _asset({bool image = false, int size = 1}) =>
    HermesStoredMedia(
      version: HermesMediaAssetVersion(
        image
            ? '11111111-1111-4111-8111-111111111111'
            : '22222222-2222-4222-8222-222222222222',
        1,
      ),
      direction: HermesMessageDirection.outbound,
      kind: image ? HermesMediaKind.image : HermesMediaKind.document,
      mimeType: image ? 'image/png' : 'text/plain',
      displayName: image ? 'image.png' : 'message.txt',
      state: HermesMediaAssetState.ready,
      size: size,
      sha256: null,
      ciphertextSize: null,
      ciphertextSha256: null,
    );

final class _Picker implements HermesMediaPickerPort {
  Uint8List? imported;
  Object? importFailure;
  Completer<void>? importBarrier;
  var imports = 0;
  var held = 0;

  @override
  Future<void> importBytesAndUse({
    required Uint8List bytes,
    required String name,
    required String mimeType,
    required HermesMediaKind kind,
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
  }) async {
    imports++;
    imported = bytes;
    expect(name, 'message.txt');
    expect(mimeType, 'text/plain');
    expect(kind, HermesMediaKind.document);
    await importBarrier?.future;
    if (importFailure case final error?) throw error;
    if (!isCurrent()) return;
    held++;
    try {
      await use(_asset(size: bytes.length));
    } finally {
      held--;
    }
  }

  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport)? onReport,
  }) async {
    if (!isCurrent()) return;
    held++;
    try {
      final hold = use(_asset(image: true));
      onReport?.call(const HermesMediaPickReport(accepted: 1, rejected: 0));
      await hold;
    } finally {
      held--;
    }
  }

  @override
  Future<Uint8List> readDraftBytes(
    HermesMediaAssetVersion version,
  ) async => base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aN1sAAAAASUVORK5CYII=',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _CodedFailure with LoggableError implements Exception {
  @override
  String get errorCode => AppErrorCode.hermesRecoveryBlocked;
}

void main() {
  late List<String> logs;
  late List<String> texts;
  late List<(HermesStoredMedia, String)> media;
  final sendButton = find.byKey(const ValueKey('hermes-send-button'));
  String getText(WidgetTester tester) =>
      tester.widget<TextField>(find.byType(TextField)).controller!.text;
  final longText = '${'row\tvalue\n' * 499}last\trow\n😀';

  setUp(() {
    logs = [];
    texts = [];
    media = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  Future<void> showComposer(
    WidgetTester tester, {
    _Picker? picker,
    bool mediaAvailable = true,
    Future<void> Function(String)? send,
    Future<void> Function(HermesStoredMedia, String)? sendMedia,
    Object? account,
    bool Function()? isRouteCurrent,
  }) => tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesChatInput(
          accountIdentity: account,
          isRouteCurrent: isRouteCurrent,
          onSend: send ?? (text) async => texts.add(text),
          mediaPicker: picker,
          onSendMedia: mediaAvailable
              ? sendMedia ??
                    (asset, caption) async => media.add((asset, caption))
              : null,
        ),
      ),
    ),
  );

  Future<void> enterAndSend(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
    await tester.tap(sendButton);
    await tester.pumpAndSettle();
  }

  for (final imageFirst in [false, true]) {
    testWidgets('long text becomes a file, image first=$imageFirst', (
      tester,
    ) async {
      final picker = _Picker();
      await showComposer(tester, picker: picker);
      if (imageFirst) {
        await tester.tap(find.byTooltip('Attach file'));
        await tester.pumpAndSettle();
      }
      await enterAndSend(tester, '  $longText  ');
      expect(texts, isEmpty);
      expect(picker.imports, 1);
      expect(picker.imported, utf8.encode(longText));
      expect(media.map((item) => item.$1.kind), [
        if (imageFirst) HermesMediaKind.image,
        HermesMediaKind.document,
      ]);
      expect(media.last.$1.displayName, 'message.txt');
      expect(media.last.$1.mimeType, 'text/plain');
      expect(media.every((item) => item.$2.isEmpty), isTrue);
      expect(getText(tester), isEmpty);
      expect(find.text('Long text sent as a file'), findsOneWidget);
      expect(
        (tester.widget<SnackBar>(find.byType(SnackBar)).margin! as EdgeInsets)
            .bottom,
        AppLayout.toastBottomChat,
      );
      expect(picker.held, 0);
    });
  }

  for (final vaultAvailable in [false, true]) {
    testWidgets(
      'long text refused when media unavailable, vault=$vaultAvailable',
      (tester) async {
        final picker = vaultAvailable ? _Picker() : null;
        await showComposer(
          tester,
          picker: picker,
          mediaAvailable: !vaultAvailable,
        );
        await enterAndSend(tester, longText);
        expect(texts, isEmpty);
        expect(media, isEmpty);
        expect(getText(tester), longText);
        expect(
          find.text(
            'Message too long: ${longText.runes.length} of 4096 characters',
          ),
          findsOneWidget,
        );
        final failure = logs.singleWhere(
          (line) => line.contains('event=ui.hermes_chat_action.failed'),
        );
        // Errors use the app's top error banner, like every other send
        // failure; only notices honour the composer placement.
        expect(find.byType(MaterialBanner), findsOneWidget);
        expect(failure, contains('operation=send'));
        expect(failure, contains('reason=text_too_long'));
        expect(failure, contains('chars=${longText.runes.length}'));
        expect(logs.join(), isNot(contains('row')));
      },
    );
  }

  testWidgets('exactly 4096 runes including emoji follows normal text send', (
    tester,
  ) async {
    final picker = _Picker();
    await showComposer(tester, picker: picker);
    final text = '${'x' * 4095}😀';
    await enterAndSend(tester, text);
    expect(texts, [text]);
    expect(media, isEmpty);
    expect(picker.imports, 0);
    expect(getText(tester), isEmpty);
  });

  testWidgets(
    'import failure preserves text and existing drafts with diagnostics',
    (tester) async {
      final picker = _Picker()
        ..importFailure = StateError('private import detail');
      await showComposer(tester, picker: picker);
      await tester.tap(find.byTooltip('Attach file'));
      await tester.pumpAndSettle();
      await enterAndSend(tester, longText);
      expect(texts, isEmpty);
      expect(media, isEmpty);
      expect(getText(tester), longText);
      expect(
        tester.widget<MediaDraftTray>(find.byType(MediaDraftTray)).drafts,
        hasLength(1),
      );
      expect(picker.held, 1);
      expect(find.text('Failed to send'), findsOneWidget);
      expect(find.text('Long text sent as a file'), findsNothing);
      final failure = logs.singleWhere(
        (line) => line.contains('event=chat.send_message.failed'),
      );
      expect(failure, contains('operation=send_long_text'));
      expect(failure, contains('reason=invalid_state'));
      expect(failure, contains('errorCode=operation_invalid_state'));
      expect(logs.join(), isNot(contains('private import detail')));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(picker.held, 0);
    },
  );

  testWidgets('batch failure keeps the text file held and retryable', (
    tester,
  ) async {
    final picker = _Picker();
    var reject = true;
    await showComposer(
      tester,
      picker: picker,
      sendMedia: (asset, caption) async {
        if (reject) throw StateError('private queue detail');
        media.add((asset, caption));
      },
    );
    await enterAndSend(tester, longText);
    expect(texts, isEmpty);
    expect(media, isEmpty);
    expect(getText(tester), isEmpty);
    final drafts = tester
        .widget<MediaDraftTray>(find.byType(MediaDraftTray))
        .drafts;
    expect(drafts, hasLength(1));
    expect(drafts.single.label, 'message.txt');
    expect(picker.held, 1);
    expect(find.text('Failed to send'), findsOneWidget);
    expect(find.text('Long text sent as a file'), findsNothing);
    final failure = logs.singleWhere(
      (line) => line.contains('event=chat.send_message.failed'),
    );
    expect(failure, contains('reason=invalid_state'));
    expect(failure, contains('errorCode=operation_invalid_state'));
    expect(logs.join(), isNot(contains('private queue detail')));
    reject = false;
    await tester.tap(sendButton);
    await tester.pumpAndSettle();
    expect(media, hasLength(1));
    expect(media.single.$2, isEmpty);
    expect(picker.imports, 1, reason: 'retry sends the existing vaulted draft');
    expect(picker.held, 0);
  });

  for (final change in ['typing', 'account', 'route']) {
    testWidgets('an import cannot send after $change changes', (tester) async {
      final picker = _Picker()..importBarrier = Completer<void>();
      var current = true;
      await showComposer(
        tester,
        picker: picker,
        account: 'first',
        isRouteCurrent: () => current,
      );
      await enterAndSend(tester, longText);
      expect(picker.imports, 1);
      switch (change) {
        case 'typing':
          await tester.enterText(find.byType(TextField), 'replacement text');
        case 'account':
          await showComposer(tester, picker: picker, account: 'second');
        case 'route':
          current = false;
      }
      picker.importBarrier!.complete();
      await tester.pumpAndSettle();
      expect(texts, isEmpty);
      expect(media, isEmpty);
      expect(picker.held, 0);
      expect(find.text('Long text sent as a file'), findsNothing);
      expect(logs.join(), contains('event=ui.hermes_chat_action.cancelled'));
      expect(logs.join(), contains('reason=intent_changed_or_batch_stopped'));
      if (change == 'typing') expect(getText(tester), 'replacement text');
    });
  }

  for (final error in <Object>[
    _CodedFailure(),
    StateError('private failure detail'),
    TimeoutException('private timeout detail'),
  ]) {
    testWidgets('text send failure is content-free: ${error.runtimeType}', (
      tester,
    ) async {
      await showComposer(tester, send: (_) async => throw error);
      await enterAndSend(tester, 'private draft');
      final timeout = error is TimeoutException;
      final event = timeout
          ? 'ui.hermes_chat_action.timed_out'
          : 'chat.send_message.failed';
      final failure = logs.singleWhere((line) => line.contains('event=$event'));
      expect(
        failure,
        contains(
          'reason=${error is LoggableError
              ? error.errorCode
              : timeout
              ? 'deadline_exceeded'
              : 'invalid_state'}',
        ),
      );
      expect(
        failure,
        contains(
          'errorCode=${timeout
              ? 'operation_timed_out'
              : error is LoggableError
              ? error.errorCode
              : 'operation_invalid_state'}',
        ),
      );
      expect(getText(tester), 'private draft');
      expect(find.text('Failed to send'), findsOneWidget);
      expect(logs.join(), isNot(contains('private')));
      if (timeout) {
        expect(logs.join(), isNot(contains('event=chat.send_message.failed')));
      }
    });
  }

  testWidgets('repository invalidText is diagnosed with reason and code', (
    tester,
  ) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftHermesMessengerRepository(db);
    await showComposer(
      tester,
      send: (_) async {
        // Force the repository's validation refusal while the input is short.
        await repository.queueText(conversationId: 1, text: 'x' * 5000);
      },
    );
    await enterAndSend(tester, 'short private draft');
    final failure = logs.singleWhere(
      (line) => line.contains('event=chat.send_message.failed'),
    );
    expect(failure, contains('reason=invalid_text'));
    expect(failure, contains('errorCode=hermes_send_refused'));
    expect(getText(tester), 'short private draft');
    expect(find.text('Failed to send'), findsOneWidget);
    expect(logs.join(), isNot(contains('short private draft')));
  });
}

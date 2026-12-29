// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_bubble.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/test_app.dart';
import '../../unit/services/hermes/hermes_inbound_liveness_test.dart'
    show InboundFixture, inboundEvent;

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(initTestPreferences);

  testWidgets('a refused Skip shows File unavailable', (tester) async {
    late InboundFixture f;
    await tester.runAsync(() async {
      f = InboundFixture();
      await f.start();
      f.raw.release();
      f.topology.events.add(inboundEvent());
      await f.session.synchronizeNow();
    });
    addTearDown(() => tester.runAsync(f.close));
    final pending = await tester.runAsync(
      () async =>
          (await f.repository.watchPendingMedia(await f.conversation()).first)
              .single,
    );
    final stale = HermesPendingMediaFile(
      receiptId: pending!.receiptId,
      transferFence: pending.transferFence + 1,
      gatewayId: pending.gatewayId,
      asset: pending.asset,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesRelaySessionProvider.overrideWith((ref) async => f.session),
          hermesPendingMediaProvider(
            3,
          ).overrideWith((ref) => Stream.value([stale])),
        ],
        child: const Scaffold(body: HermesPendingMedia(conversationId: 3)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Skip this file'));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(find.text('File unavailable'), findsNWidgets(2));
  });

  testWidgets('a held Skip has a UI deadline and enables the buttons again', (
    tester,
  ) async {
    final hold = Completer<void>();
    bool Function()? originalCaller;
    const file = HermesPendingMediaFile(
      receiptId: 1,
      transferFence: 1,
      gatewayId: 'synthetic',
      asset: HermesStoredMedia(
        version: HermesMediaAssetVersion(
          '22222222-2222-4222-8222-222222222222',
          1,
        ),
        direction: HermesMessageDirection.inbound,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'Synthetic.txt',
        state: HermesMediaAssetState.unavailable,
        size: null,
        sha256: null,
        ciphertextSize: null,
        ciphertextSha256: null,
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesPendingMediaProvider(
            3,
          ).overrideWith((ref) => Stream.value([file])),
          hermesPendingMediaActionProvider.overrideWithValue((
            file,
            decline, {
            callerIsCurrent,
          }) async {
            originalCaller = callerIsCurrent;
            await hold.future;
          }),
        ],
        child: const Scaffold(body: HermesPendingMedia(conversationId: 3)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Skip this file'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 21));
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Skip this file'))
          .onPressed,
      isNotNull,
    );
    expect(find.text('File unavailable'), findsNWidgets(2));
    expect(originalCaller!(), isFalse);
    hold.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('restarted inbound work shows Retry enabled and Skip works', (
    tester,
  ) async {
    late InboundFixture f;
    await tester.runAsync(() async {
      f = InboundFixture();
      await f.start();
      f.raw.release();
      f.topology.events.add(inboundEvent());
      await f.session.synchronizeNow();
      await f.restartInterrupted();
    });
    addTearDown(() => tester.runAsync(f.close));
    final pending = await tester.runAsync(
      () async =>
          (await f.repository.watchPendingMedia(await f.conversation()).first)
              .single,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          hermesRelaySessionProvider.overrideWith((ref) async => f.session),
          hermesPendingMediaProvider(
            3,
          ).overrideWith((ref) => Stream.value([pending!])),
        ],
        child: const Scaffold(body: HermesPendingMedia(conversationId: 3)),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'Retry'))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.text('Skip this file'));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(
      await tester.runAsync(
        () async =>
            f.repository.watchPendingMedia(await f.conversation()).first,
      ),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

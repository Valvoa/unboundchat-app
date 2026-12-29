// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

const _boundary = ValueKey('unfinished-golden');
const _capture = bool.fromEnvironment('CRASHREC_CAPTURE');

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    testWidgets('unfinished row ${brightness.name} golden and semantics', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await initTestPreferences();
      var discarded = 0;
      final semantics = tester.ensureSemantics();
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: Scaffold(
          body: Center(
            child: RepaintBoundary(
              key: _boundary,
              child: Builder(
                builder: (context) => ColoredBox(
                  color: Theme.of(context).colorScheme.primaryContainer,
                  child: SizedBox(
                    width: 320,
                    child: HermesDeliveryStatus(
                      delivery: const HermesMessageDelivery(
                        localMessageId: 7,
                        status: HermesMessageDeliveryStatus.sent,
                        canRetry: false,
                        canCancel: false,
                        recoveryRequestId: 'request',
                        recoveryState: HermesUnfinishedState.awaitingDecision,
                      ),
                      onDiscard: (_) => discarded++,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(
        find.bySemanticsLabel('Hermes stopped before finishing this'),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel('Discard'), findsOneWidget);
      expect(
        tester.getSize(find.byKey(const ValueKey('hermes-discard-7'))).height,
        greaterThanOrEqualTo(44),
      );
      await expectLater(
        find.byKey(_boundary),
        matchesGoldenFile('goldens/hermes_unfinished_${brightness.name}.png'),
      );
      await tester.tap(find.text('Discard'));
      expect(discarded, 1);
      semantics.dispose();
    });
  }

  if (_capture) {
    for (final brightness in Brightness.values) {
      for (final after in [false, true]) {
        testWidgets(
          'capture ${after ? 'after' : 'before'} ${brightness.name} phone chat',
          (tester) async {
            prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
            await initTestPreferences();
            final db = createTestDatabase();
            addTearDown(db.close);
            final controller = HermesMessageHistoryController();
            addTearDown(controller.dispose);
            final message = buildTestMessage(
              id: 7,
              content: 'Check the files and update the report.',
              createdAt: DateTime(2026, 10, 29, 10, 15),
            );
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: DesignGoldenFormFactor.mobile,
              overrides: [databaseProvider.overrideWithValue(db)],
              home: RepaintBoundary(
                key: _boundary,
                child: AppCanvas(
                  child: Scaffold(
                    appBar: AppBar(title: const Text('Hermes')),
                    body: HermesMessageHistory(
                      messages: [message],
                      controller: controller,
                      richMessages: [
                        HermesConversationMessage(
                          message: message,
                          textFormat: HermesTextFormat.plain,
                          reply: null,
                          reactions: const [],
                          relayBinding: const HermesRelayMessageBinding(
                            relayMessageId: 'outgoing',
                          ),
                        ),
                      ],
                      canReply: true,
                      deliveryByMessageId: {
                        7: HermesMessageDelivery(
                          localMessageId: 7,
                          status: HermesMessageDeliveryStatus.sent,
                          canRetry: false,
                          canCancel: false,
                          recoveryRequestId: after ? 'request' : null,
                          recoveryState: after
                              ? HermesUnfinishedState.awaitingDecision
                              : null,
                        ),
                      },
                      onDiscard: (_) {},
                    ),
                  ),
                ),
              ),
            );
            for (var frame = 0; frame < 5; frame++) {
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(tester.takeException(), isNull);
            if (after) expect(find.text('Discard'), findsOneWidget);
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(_boundary),
            );
            await tester.runAsync(() async {
              final image = await boundary.toImage(pixelRatio: 2);
              final bytes = (await image.toByteData(
                format: ui.ImageByteFormat.png,
              ))!;
              image.dispose();
              final shots = await Directory(
                'build/crashrec-shots',
              ).create(recursive: true);
              await File(
                '${shots.path}/${after ? 'after' : 'before'}-${brightness.name}.png',
              ).writeAsBytes(bytes.buffer.asUint8List());
            });
          },
        );
      }
    }
  }

  testWidgets(
    'discard in flight and unknown use existing status wording without actions',
    (tester) async {
      for (final state in [
        HermesUnfinishedState.discarding,
        HermesUnfinishedState.unconfirmed,
        HermesUnfinishedState.interrupted,
      ]) {
        await pumpDesignGolden(
          tester,
          brightness: Brightness.light,
          formFactor: DesignGoldenFormFactor.mobile,
          home: Scaffold(
            body: HermesDeliveryStatus(
              delivery: HermesMessageDelivery(
                localMessageId: 7,
                status: HermesMessageDeliveryStatus.sent,
                canRetry: false,
                canCancel: false,
                recoveryRequestId: 'request',
                recoveryState: state,
              ),
              onDiscard: (_) {},
            ),
          ),
        );
        expect(
          find.text(
            state == HermesUnfinishedState.discarding
                ? 'Sending'
                : state == HermesUnfinishedState.interrupted
                ? 'Interrupted'
                : 'Response not confirmed.',
          ),
          findsOneWidget,
        );
        expect(find.byType(TextButton), findsNothing);
      }
    },
  );
}

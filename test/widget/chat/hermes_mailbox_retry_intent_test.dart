// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';

const _text = 'PRIVATE-REFUSED-TEXT';
const _reason =
    'The server’s message queue is full. We’ll retry while this chat '
    'is open and your draft is unchanged.';
const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('11111111-1111-4111-8111-111111111111', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.document,
  mimeType: 'text/plain',
  displayName: 'PRIVATE-STAGED-FILE.txt',
  state: HermesMediaAssetState.ready,
  size: 3,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

class _Picker implements HermesMediaPickerPort {
  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    if (isCurrent()) await use(_asset);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected picker operation');
}

Future<void> _mount(WidgetTester tester, HermesChatInput input) async {
  await tester.pumpWidget(
    ProviderScope(
      child: MaterialApp(
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(body: input),
      ),
    ),
  );
  await tester.enterText(find.byType(TextField), _text);
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
  await tester.pumpAndSettle();
  expect(find.text('Not sent'), findsOneWidget);
}

void main() {
  testWidgets('staging files invalidates a refused text retry', (tester) async {
    var textCalls = 0;
    var mediaCalls = 0;
    await _mount(
      tester,
      HermesChatInput(
        mediaPicker: _Picker(),
        onSend: (_) async {
          textCalls++;
          throw const HermesMailboxCapacityException();
        },
        onSendMedia: (_, _) async => mediaCalls++,
      ),
    );
    await tester.tap(find.byTooltip('Attach file'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 301));
    await tester.pumpAndSettle();
    expect(mediaCalls, 0, reason: 'Staging a file is not Send consent');
    expect(textCalls, 1);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      _text,
    );
    // Removing the file cannot resurrect the refused text's old consent.
    await tester.tap(
      find.byKey(
        const ValueKey(
          'media-draft-remove-11111111-1111-4111-8111-111111111111:1',
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 301));
    expect(textCalls, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final edited in [false, true]) {
    testWidgets(
      'dialog uncover revalidates original retry intent: edited=$edited',
      (tester) async {
        final sent = <String>[];
        await _mount(
          tester,
          HermesChatInput(
            onSend: (text) async {
              sent.add(text);
              if (sent.length == 1) {
                throw const HermesMailboxCapacityException();
              }
            },
          ),
        );
        final context = tester.element(find.byType(TextField));
        unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => const AlertDialog(content: Text('Cover')),
          ),
        );
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 31));
        expect(sent, [_text]);
        Navigator.of(context).pop();
        await tester.pumpAndSettle();
        if (edited) {
          await tester.enterText(find.byType(TextField), 'NEW-UNSENT-INTENT');
        }
        await tester.pump(const Duration(seconds: 301));
        await tester.pumpAndSettle();
        expect(sent, edited ? [_text] : [_text, _text]);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          edited ? 'NEW-UNSENT-INTENT' : isEmpty,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  testWidgets('pre-admission copy describes the actual draft lifetime', (
    tester,
  ) async {
    await _mount(
      tester,
      HermesChatInput(
        onSend: (_) async {
          throw const HermesMailboxCapacityException();
        },
      ),
    );
    expect(find.text(_reason), findsOneWidget);
    expect(find.textContaining('Your message is saved'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/recovery_phrase_display.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/services/clipboard/rich_clipboard_service.dart';

import '../../helpers/test_app.dart';

// Models a qualifying atomic native operation, not Flutter get-then-set.
class _OwnedClipboard implements RecoveryClipboardOwnershipBackend {
  Object? head;
  String? text;
  int clears = 0;
  @override
  Future<RecoveryClipboardWriteReceipt> writeOwnedText(String value) async {
    text = value;
    head = Object();
    return RecoveryClipboardWriteReceipt.owned(
      head!,
      RecoveryClipboardExpiryKind.conditionalTimer,
    );
  }

  @override
  Future<bool> compareAndClear(Object ownership) async {
    if (!identical(head, ownership)) return false;
    text = null;
    head = null;
    clears++;
    return true;
  }

  void externalCopy(String value) {
    text = value;
    head = Object();
  }
}

class _HeldOwnedClipboard extends _OwnedClipboard {
  final entered = Completer<void>();
  final release = Completer<void>();
  final writes = <String>[];

  @override
  Future<RecoveryClipboardWriteReceipt> writeOwnedText(String value) async {
    writes.add(value);
    if (writes.length == 1) {
      entered.complete();
      await release.future;
    }
    return super.writeOwnedText(value);
  }
}

void main() {
  test('overlapping recovery copies join the actual preceding write', () async {
    final backend = _HeldOwnedClipboard();
    final service = RichClipboardService(recoveryClipboard: backend);
    final first = service.copyRecoveryPhrase('Synthetic first');
    await backend.entered.future;
    final second = service.copyRecoveryPhrase('Synthetic second');
    expect(backend.writes, ['Synthetic first']);
    backend.release.complete();
    final firstOwner = await first;
    final secondOwner = await second;
    expect(firstOwner, isNotNull);
    expect(secondOwner, isNotNull);
    expect(backend.writes, ['Synthetic first', 'Synthetic second']);
    expect(backend.text, 'Synthetic second');
    firstOwner!.retire();
    secondOwner!.retire();
  });

  for (final replaceWithOtherText in [true, false]) {
    testWidgets(
      'clipboard expiry preserves ${replaceWithOtherText ? 'unrelated content' : 'the newer phrase copy'}',
      (tester) async {
        String? clipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String?;
              return null;
            }
            if (call.method == 'Clipboard.getData') {
              return {'text': clipboard};
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: const Scaffold(
              body: RecoveryPhraseDisplay(words: ['synthetic', 'phrase']),
            ),
          ),
        );
        await tester.tap(find.text(AppLocalizationsEn().copyAll));
        await tester.pump();
        expect(clipboard, 'synthetic phrase');
        await tester.pump(const Duration(seconds: 30));
        if (replaceWithOtherText) {
          clipboard = 'Unrelated synthetic text';
        } else {
          await tester.tap(find.text(AppLocalizationsEn().copyAll));
          await tester.pump();
        }
        await tester.pump(const Duration(seconds: 30));
        expect(
          clipboard,
          replaceWithOtherText
              ? 'Unrelated synthetic text'
              : 'synthetic phrase',
        );
        await tester.pump(const Duration(seconds: 30));
        expect(
          clipboard,
          replaceWithOtherText
              ? 'Unrelated synthetic text'
              : 'synthetic phrase',
        );
      },
    );
  }

  for (final externalCopy in [false, true]) {
    testWidgets(
      'qualified owned expiry ${externalCopy ? 'preserves external copy' : 'clears only newest unchanged copy'}',
      (tester) async {
        final clipboard = _OwnedClipboard();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              recoveryPhraseClipboardProvider.overrideWithValue(
                RichClipboardService(recoveryClipboard: clipboard),
              ),
            ],
            child: const Scaffold(
              body: RecoveryPhraseDisplay(words: ['synthetic', 'phrase']),
            ),
          ),
        );
        await tester.tap(find.text(AppLocalizationsEn().copyAll));
        await tester.pump();
        expect(clipboard.text, 'synthetic phrase');
        await tester.pump(const Duration(seconds: 30));
        await tester.tap(find.text(AppLocalizationsEn().copyAll));
        await tester.pump();
        expect(clipboard.text, 'synthetic phrase');
        if (externalCopy) clipboard.externalCopy('Unrelated synthetic text');
        await tester.pump(const Duration(seconds: 30));
        expect(clipboard.clears, 0);
        expect(
          clipboard.text,
          externalCopy ? 'Unrelated synthetic text' : 'synthetic phrase',
        );
        await tester.pump(const Duration(seconds: 30));
        expect(clipboard.clears, externalCopy ? 0 : 1);
        expect(
          clipboard.text,
          externalCopy ? 'Unrelated synthetic text' : null,
        );
      },
    );
  }
  testWidgets('disposing a phrase retires only its own expiry', (tester) async {
    final clipboard = _OwnedClipboard();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          recoveryPhraseClipboardProvider.overrideWithValue(
            RichClipboardService(recoveryClipboard: clipboard),
          ),
        ],
        child: const Scaffold(
          body: RecoveryPhraseDisplay(words: ['synthetic', 'phrase']),
        ),
      ),
    );
    await tester.tap(find.text(AppLocalizationsEn().copyAll));
    await tester.pump();
    expect(clipboard.text, 'synthetic phrase');
    await tester.pumpWidget(const SizedBox());
    clipboard.externalCopy('Unrelated synthetic text');
    await tester.pump(const Duration(seconds: 90));
    expect(clipboard.clears, 0);
    expect(clipboard.text, 'Unrelated synthetic text');
  });

  testWidgets('revealing a phrase reports that it was seen', (tester) async {
    final changes = <bool>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: RecoveryPhraseDisplay(
            words: List.generate(12, (index) => 'word$index'),
            initiallyBlurred: true,
            onRevealedChanged: changes.add,
          ),
        ),
      ),
    );

    expect(changes, isEmpty);
    await tester.tap(find.text(AppLocalizationsEn().showPhrase));
    await tester.pump();
    expect(changes, [true]);
    await tester.tap(find.text(AppLocalizationsEn().hidePhrase));
    await tester.pump();
    expect(changes, [true, false]);
  });

  testWidgets('reduced motion reveals words immediately', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: RecoveryPhraseDisplay(
              words: List.generate(12, (index) => 'word$index'),
              initiallyBlurred: true,
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text(AppLocalizationsEn().showPhrase));
    await tester.pump();
    final lastCell = find.byKey(const ValueKey('recovery-word-11'));
    expect(
      tester
          .widget<Opacity>(
            find.descendant(of: lastCell, matching: find.byType(Opacity)).first,
          )
          .opacity,
      1,
    );
    expect(find.text('word0'), findsOneWidget);
  });

  testWidgets('reveal reaches the first cell before the last', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: RecoveryPhraseDisplay(
            words: List.generate(12, (index) => 'word$index'),
            initiallyBlurred: true,
          ),
        ),
      ),
    );
    await tester.tap(find.text(AppLocalizationsEn().showPhrase));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    double opacity(int index) => tester
        .widget<Opacity>(
          find
              .descendant(
                of: find.byKey(ValueKey('recovery-word-$index')),
                matching: find.byType(Opacity),
              )
              .first,
        )
        .opacity;
    expect(opacity(0), 1);
    expect(opacity(11), lessThan(1));
  });
}

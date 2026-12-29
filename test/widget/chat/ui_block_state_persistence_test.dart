// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_number_slider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  late AppDatabase db;
  late int id;
  setUp(() async {
    db = createTestDatabase();
    final conversation = await insertTestConversation(db);
    id = (await insertTestMessage(db, conversationId: conversation.id)).id;
  });
  tearDown(() => db.close());

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    await tester.pump();
  }

  Future<void> mount(
    WidgetTester tester, {
    String? source,
    Future<bool> Function(String)? send,
    Future<Message?>? loaded,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          databaseProvider.overrideWithValue(db),
          if (loaded != null)
            uiBlockStateProvider(id).overrideWith((ref) => loaded),
        ],
        child: Scaffold(
          body: SingleChildScrollView(
            child: UiAwareMarkdown(
              messageId: id,
              text: '```ui\n${source ?? uiBlockSources['calc']}\n```',
              markdownBuilder: Text.new,
              onUiBlockSend: send,
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> flush(WidgetTester tester) async {
    final container = ProviderScope.containerOf(
      tester.element(find.byType(UiAwareMarkdown)),
    );
    await tester.runAsync(
      () => container.read(uiBlockStateWriterProvider).flush(),
    );
  }

  testWidgets(
    'cleared default selection survives reopening and stays required',
    (tester) async {
      const source =
          '{"type":"form","fields":[{"id":"route","label":"Route",'
          '"kind":"select","options":["Rail","Road"],"default":"Rail",'
          '"required":true}]}';
      await mount(tester, source: source, send: (_) async => true);
      final select = find.byType(SegmentedButton<String>);
      expect(tester.widget<SegmentedButton<String>>(select).selected, {'Rail'});
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull,
      );
      await tester.tap(find.text('Rail'));
      await tester.pump();
      expect(tester.widget<SegmentedButton<String>>(select).selected, isEmpty);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await flush(tester);
      await tester.pumpWidget(const SizedBox());
      await mount(tester, source: source, send: (_) async => true);
      expect(tester.widget<SegmentedButton<String>>(select).selected, isEmpty);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
      await tester.tap(find.text('Road'));
      await tester.pump();
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNotNull,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('defaults stay visible but disabled until the saved row loads', (
    tester,
  ) async {
    final pending = Completer<Message?>();
    await mount(tester, loaded: pending.future);
    expect(
      tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).onChanged,
      isNull,
    );
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    pending.complete(
      await tester.runAsync(
        () =>
            (db.select(db.messages)..where((t) => t.id.equals(id))).getSingle(),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).onChanged,
      isNotNull,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('load failure shows the shared error and retry action', (
    tester,
  ) async {
    final pending = Completer<Message?>();
    await mount(tester, loaded: pending.future);
    pending.completeError(StateError('Synthetic load failure'));
    await tester.pump();
    await tester.pump();
    final l10n = AppLocalizations.of(tester.element(find.byType(Scaffold)))!;
    expect(find.text(l10n.couldNotLoadThisSection), findsOneWidget);
    expect(find.text(l10n.retry), findsOneWidget);
    expect(find.byType(UiNumberSlider), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'scroll recycling before debounce keeps the draft in the same account',
    (tester) async {
      var visible = true;
      late StateSetter show;
      await tester.pumpWidget(
        createTestApp(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                show = setState;
                return visible
                    ? UiAwareMarkdown(
                        messageId: id,
                        text: '```ui\n${uiBlockSources['calc']}\n```',
                        markdownBuilder: Text.new,
                      )
                    : const SizedBox();
              },
            ),
          ),
        ),
      );
      await settle(tester);
      tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).onChanged!(6);
      show(() => visible = false);
      await tester.pump();
      await tester.pump();
      show(() => visible = true);
      await tester.pump();
      await settle(tester);
      expect(
        tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).value,
        6,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('edits debounce for 400ms before writing', (tester) async {
    await mount(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(UiAwareMarkdown)),
    );
    tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).onChanged!(7);
    await tester.pump(const Duration(milliseconds: 399));
    final before = await tester.runAsync(
      () => (db.select(db.messages)..where((t) => t.id.equals(id))).getSingle(),
    );
    expect(before!.uiBlockState, isNull);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.runAsync(
      () => container.read(uiBlockStateWriterProvider).flush(),
    );
    final after = await tester.runAsync(
      () => (db.select(db.messages)..where((t) => t.id.equals(id))).getSingle(),
    );
    expect(after!.uiBlockState, contains('7.0'));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'load disables controls; slider survives fresh tree; changed source resets',
    (tester) async {
      await mount(tester);
      final slider = find.byType(UiNumberSlider);
      tester.widget<UiNumberSlider>(slider).onChanged!(5);
      await tester.pump();
      await flush(tester);
      await tester.pumpWidget(const SizedBox());
      await mount(tester);
      expect(tester.widget<UiNumberSlider>(slider).value, 5);
      await mount(
        tester,
        source: uiBlockSources['calc']!.replaceFirst(
          'Fare estimate',
          'Changed',
        ),
      );
      expect(tester.widget<UiNumberSlider>(slider).value, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('raw calc input and steps survive fresh widgets', (tester) async {
    await mount(tester);
    await tester.enterText(find.byType(TextField), '-');
    await flush(tester);
    await tester.pumpWidget(const SizedBox());
    await mount(tester);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '-',
    );
    await mount(tester, source: uiBlockSources['steps']);
    await tester.tap(find.byType(Checkbox).first);
    await flush(tester);
    await tester.pumpWidget(const SizedBox());
    await mount(tester, source: uiBlockSources['steps']);
    expect(tester.widget<Checkbox>(find.byType(Checkbox).first).value, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  for (final accepted in [true, false]) {
    testWidgets('form clears only after accepted send=$accepted', (
      tester,
    ) async {
      const source =
          '{"type":"form","fields":[{"id":"name","label":"Name","kind":"text"}]}';
      await mount(tester, source: source, send: (_) async => accepted);
      await tester.enterText(find.byType(TextFormField), 'Draft');
      await flush(tester);
      await tester.tap(find.byType(FilledButton));
      await tester.pump();
      await flush(tester);
      await tester.pumpWidget(const SizedBox());
      await mount(tester, source: source, send: (_) async => accepted);
      final input = tester.widget<TextField>(find.byType(TextField));
      expect(input.controller!.text, accepted ? '' : 'Draft');
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'account switch drops pending writes and clears displayed drafts',
    (tester) async {
      await mount(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(UiAwareMarkdown)),
      );
      final writer = container.read(uiBlockStateWriterProvider);
      tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).onChanged!(6);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('new-account'));
      await tester.pump();
      await tester.runAsync(writer.flush);
      final row = await tester.runAsync(
        () =>
            (db.select(db.messages)..where((t) => t.id.equals(id))).getSingle(),
      );
      expect(row!.uiBlockState, isNull);
      expect(
        tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).onChanged,
        isNull,
      );
      expect(
        tester.widget<UiNumberSlider>(find.byType(UiNumberSlider)).value,
        2,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}

// SPDX-License-Identifier: MIT
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

void main() {
  const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  final launcherCalls = <MethodCall>[];
  final platformCalls = <MethodCall>[];

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    launcherCalls.clear();
    platformCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, (call) async {
          launcherCalls.add(call);
          return true;
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          platformCalls.add(call);
          return null;
        });
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Widget subject(Message message, {String? contentOverride, String? query}) {
    return createTestApp(
      overrides: const [],
      theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
      child: Scaffold(
        body: SizedBox(
          width: 320,
          child: TextBubble(
            message: message,
            isUser: message.role == MessageRole.user,
            contentOverride: contentOverride,
            highlightQuery: query,
          ),
        ),
      ),
    );
  }

  testWidgets('bubble menu copies the readable whole answer', (tester) async {
    PlatformUI.debugIsDesktopOverride = true;
    final clipboard = _Clipboard();
    when(() => clipboard.copyAsRichText(any())).thenAnswer((_) async => true);
    const source =
        'Before\n```ui\n{"type":"stats","items":[{"label":"Count","value":"12"}]}\n```';
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: const Scaffold(
          body: TextBubble.content(
            content: source,
            isUser: false,
            highlightQuery: 'Count',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.textContaining('Count', findRichText: true).first,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    verify(() => clipboard.copyAsRichText('Before\nCount: 12')).called(1);
  });

  testWidgets('content-only Markdown renders without a Message', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: TextBubble.content(
            content: 'A **bold** caption',
            isUser: false,
            richContentPolicy: MessageTextRichContentPolicy.textOnly,
          ),
        ),
      ),
    );
    expect(find.textContaining('bold', findRichText: true), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  Future<void> expectAndroidSelectionMenu(
    WidgetTester tester,
    Finder target,
  ) async {
    await tester.longPressAt(tester.getCenter(target));
    await tester.pump();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Select all'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }

  Future<void> showEditableSelectionMenu(WidgetTester tester) async {
    final selectableText = tester.widget<SelectableText>(
      find.byType(SelectableText),
    );
    expect(selectableText.contextMenuBuilder, isNotNull);

    final state = tester.state<EditableTextState>(find.byType(EditableText));
    state.renderEditable.selectWordsInRange(
      from: Offset.zero,
      cause: SelectionChangedCause.longPress,
    );
    expect(state.showToolbar(), isTrue);
    await tester.pump();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsOneWidget);
    expect(find.text('Select all'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'partial assistant copy beside a chart keeps just the selection',
    (tester) async {
      const prose = 'Alpha bravo charlie delta';
      await tester.pumpWidget(
        subject(
          buildTestMessage(
            role: MessageRole.assistant,
            content:
                '$prose\n```ui\n{"type":"chart","kind":"bar","labels":["Jan"],"series":[{"name":"Sales","values":[2]}]}\n```',
          ),
        ),
      );
      await tester.pumpAndSettle();
      final state = tester.state<EditableTextState>(find.byType(EditableText));
      state.renderEditable.selectWordsInRange(
        from: Offset.zero,
        cause: SelectionChangedCause.longPress,
      );
      expect(state.showToolbar(), isTrue);
      await tester.pump();
      // The other Copy control belongs to the chart itself.
      await tester.tap(find.text('Copy').last);
      await tester.pump();
      final copy = platformCalls.singleWhere(
        (call) => call.method == 'Clipboard.setData',
      );
      final text = (copy.arguments as Map)['text'] as String;
      expect(text, isNotEmpty);
      expect(prose, contains(text));
      expect(text, isNot(prose));
      expect(text, isNot(contains('Jan')));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'user text long press exposes copy, share, and select all',
    (tester) async {
      const content = 'Alpha bravo charlie delta';
      await tester.pumpWidget(subject(_message(MessageRole.user, content)));
      await tester.pump();

      await showEditableSelectionMenu(tester);
      await tester.tap(find.text('Copy'));
      await tester.pump();

      final clipboardCall = platformCalls.singleWhere(
        (call) => call.method == 'Clipboard.setData',
      );
      final copiedText = (clipboardCall.arguments as Map)['text'] as String;
      expect(copiedText, isNotEmpty);
      expect(content, contains(copiedText));
      expect(copiedText, isNot(content));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'simple assistant text exposes the adaptive selection menu',
    (tester) async {
      const content = 'Alpha **bravo** charlie delta';
      await tester.pumpWidget(
        subject(_message(MessageRole.assistant, content)),
      );
      await tester.pump();

      final selectableText = find.byType(SelectableText);
      expect(selectableText, findsOneWidget);
      await showEditableSelectionMenu(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'complex assistant Markdown is selectable on mobile',
    (tester) async {
      await tester.pumpWidget(subject(_complexMessage()));
      await tester.pump();

      expect(find.byType(SelectionArea), findsOneWidget);
      final firstItem = find.textContaining('First item', findRichText: true);
      await expectAndroidSelectionMenu(tester, firstItem.first);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'sized invalid Markdown images render without a network request',
    (tester) async {
      final message = _message(
        MessageRole.assistant,
        '# Image\n\n![100x200](ftp://invalid.example/image.png)',
      );
      await tester.pumpWidget(subject(message));
      await tester.pump();

      expect(find.byType(CachedNetworkImage), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'short taps open the correct complex Markdown link once',
    (tester) async {
      const secondUrl = 'https://example.com/two';
      final message = _message(
        MessageRole.assistant,
        '# Sources\n\n- [First source](https://example.com/one)\n'
        '- [Second wrapped source title]($secondUrl)',
      );
      await tester.pumpWidget(subject(message));
      await tester.pump();

      final secondLink = find.textContaining(
        'Second wrapped source title',
        findRichText: true,
      );
      await tester.tap(secondLink.first);
      await tester.pumpAndSettle();

      // Like the Links chips, a tap launches without a canLaunchUrl gate.
      expect(
        launcherCalls.where((call) => call.method == 'canLaunch'),
        isEmpty,
      );
      expect(
        launcherCalls.where((call) => call.method == 'launch'),
        hasLength(1),
      );
      expect(launcherCalls.last.arguments, containsPair('url', secondUrl));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  // N13 (phone check 1.5.156): the answer below, rebuilt once with the same
  // text, ignored taps on its inline source link and its "1" badge.
  const sourceUrl = 'https://en.wikipedia.org/wiki/Pelje%C5%A1ac_Bridge';
  const citedAnswer =
      '**The bridge bypasses the Neum corridor.** [1]\n\n'
      '| Detail | Value |\n|---|---|\n| Length | 2,404 metres |\n\n'
      'Source: [1 — Pelješac Bridge, Wikipedia]($sourceUrl)';

  Future<void> pumpRebuiltAnswer(WidgetTester tester, Message message) async {
    for (final revision in [0, 1]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
          child: Scaffold(
            body: SizedBox(
              width: 360,
              child: Column(
                children: [
                  Text('revision $revision'),
                  TextBubble(message: message, isUser: false),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }
  }

  List<Object?> launchedUrls() => [
    for (final call in launcherCalls)
      if (call.method == 'launch') (call.arguments as Map)['url'],
  ];

  testWidgets(
    'an inline source link still opens after the answer rebuilds',
    (tester) async {
      await pumpRebuiltAnswer(
        tester,
        _message(MessageRole.assistant, citedAnswer),
      );

      await tester.tap(
        find.textContaining('Pelješac Bridge, Wikipedia', findRichText: true),
      );
      await tester.pumpAndSettle();

      expect(launchedUrls(), [sourceUrl]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'a citation badge opens its numbered source after a rebuild',
    (tester) async {
      await pumpRebuiltAnswer(
        tester,
        _message(MessageRole.assistant, citedAnswer),
      );

      await tester.tap(find.text('1'));
      await tester.pumpAndSettle();

      expect(launchedUrls(), [sourceUrl]);
      expect(
        find.ancestor(
          of: find.text('1'),
          matching: find.byWidgetPredicate(
            (widget) => widget is Semantics && widget.properties.link == true,
          ),
        ),
        findsOneWidget,
        reason: 'assistive technology must announce the badge as a link',
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('desktop and Hermes badges open their source too', (
    tester,
  ) async {
    for (final hermes in [false, true]) {
      PlatformUI.debugIsDesktopOverride = !hermes;
      launcherCalls.clear();
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SizedBox(
              width: 360,
              child: TextBubble(
                message: _message(MessageRole.assistant, citedAnswer),
                isUser: false,
                selectionOwnedByAncestor: hermes,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('1'));
      await tester.pumpAndSettle();
      expect(launchedUrls(), [sourceUrl], reason: 'hermes=$hermes');
    }
  });

  testWidgets(
    'a badge kept by the renderer finds a source that arrives later',
    (tester) async {
      // gpt_markdown keeps an unchanged list item's spans, badge included,
      // when text is appended below it, as it is while an answer streams.
      const claim = '# Claims\n\n- The bridge opened in 2022 [1]';
      for (final content in [
        claim,
        '$claim\n\n[1]: https://example.com/source',
      ]) {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            theme: AppTheme.light.copyWith(platform: TargetPlatform.android),
            child: Scaffold(
              body: SizedBox(
                width: 360,
                child: TextBubble.content(content: content, isUser: false),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await tester.tap(find.text('1').first);
      await tester.pumpAndSettle();

      expect(launchedUrls(), ['https://example.com/source']);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'a badge with no source of its own stays inert',
    (tester) async {
      await pumpRebuiltAnswer(
        tester,
        _message(
          MessageRole.assistant,
          '# Claim\n\nThe bridge opened in 2022. [3]\n\n'
          '- [Only source](https://example.com/only)',
        ),
      );

      await tester.tap(find.text('3'));
      await tester.pumpAndSettle();

      expect(launcherCalls, isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'an inline link that cannot open says so',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(urlLauncherChannel, (call) async {
            launcherCalls.add(call);
            throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
          });
      await pumpRebuiltAnswer(
        tester,
        _message(MessageRole.assistant, citedAnswer),
      );

      await tester.tap(
        find.textContaining('Pelješac Bridge, Wikipedia', findRichText: true),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(launchedUrls(), [sourceUrl]);
      expect(find.text('Could not open URL: Unknown error'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'long pressing a complex Markdown link selects without opening',
    (tester) async {
      final message = _message(
        MessageRole.assistant,
        '# Source\n\n- [Selectable link](https://example.com/select)',
      );
      await tester.pumpWidget(subject(message));
      await tester.pump();

      final link = find.textContaining('Selectable link', findRichText: true);
      await expectAndroidSelectionMenu(tester, link.first);
      expect(launcherCalls, isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'content overrides and search highlights remain selectable',
    (tester) async {
      final message = _message(MessageRole.assistant, '# Original\n\n- item');
      await tester.pumpWidget(
        subject(message, contentOverride: '# نتيجة 😀\n\n- عنصر'),
      );
      await tester.pump();
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(subject(message, query: 'Original'));
      await tester.pump();
      expect(find.byType(SelectionArea), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('complex assistant content keeps SelectionArea on desktop', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;

    await tester.pumpWidget(subject(_complexMessage()));
    await tester.pump();

    expect(find.byType(SelectionArea), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'links in a message with a details block tap once and long-press selects',
    (tester) async {
      // Each part keeps the ordinary mobile selectable path: a raw
      // SelectionArea around the parts competes with nested link recognizers.
      const url = 'https://example.com/details';
      await tester.pumpWidget(
        subject(
          _message(
            MessageRole.assistant,
            '# Sources\n\n- [Linked source]($url)\n\n'
            '<details>\n<summary>More</summary>\n\nHidden body\n\n</details>',
          ),
        ),
      );
      await tester.pump();

      final link = find.textContaining('Linked source', findRichText: true);
      await expectAndroidSelectionMenu(tester, link.first);
      expect(launcherCalls, isEmpty);

      await tester.tapAt(const Offset(1, 1));
      await tester.pumpAndSettle();
      await tester.tap(link.first);
      await tester.pumpAndSettle();
      expect(
        launcherCalls.where((call) => call.method == 'launch'),
        hasLength(1),
      );
      expect(launcherCalls.last.arguments, containsPair('url', url));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('a message with a details block has one desktop SelectionArea', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;

    await tester.pumpWidget(subject(_detailsMessage()));
    await tester.pump();

    expect(find.byType(SelectionArea), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'details body link keeps tap listener outside selection',
    (tester) async {
      const url = 'https://example.com/body';
      await tester.pumpWidget(
        subject(
          _message(
            MessageRole.assistant,
            '<details open>\n<summary>More</summary>\n\n'
            '# Body\n\n- [Body link]($url)\n\n</details>',
          ),
        ),
      );
      await tester.pump();

      final link = find.textContaining('Body link', findRichText: true).first;
      final selection = find.ancestor(
        of: link,
        matching: find.byType(SelectionArea),
      );
      expect(selection, findsOneWidget);
      final tapListener = find.ancestor(
        of: link,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Listener &&
              widget.onPointerMove != null &&
              widget.onPointerUp != null &&
              widget.behavior == HitTestBehavior.translucent,
        ),
      );
      expect(tapListener, findsOneWidget);
      expect(
        find.ancestor(of: selection, matching: tapListener),
        findsOneWidget,
      );
      await tester.tap(link);
      await tester.pumpAndSettle();
      expect(launcherCalls.last.arguments, containsPair('url', url));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}

Message _detailsMessage() {
  return _message(
    MessageRole.assistant,
    '# Complex response\n\n- First item\n- Second item\n\n'
    '<details>\n<summary>More</summary>\n\nHidden body\n\n</details>',
  );
}

Message _complexMessage() {
  return _message(
    MessageRole.assistant,
    '# Complex response\n\n- First item\n- Second item',
  );
}

Message _message(MessageRole role, String content) {
  return buildTestMessage(role: role, content: content);
}

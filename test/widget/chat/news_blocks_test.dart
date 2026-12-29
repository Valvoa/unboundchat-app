// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/news/ui_news.dart';
import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import '../../unit/features/chat/ui_blocks/news_validation_test.dart'
    as fixtures;

class _Launcher extends UrlLauncherPlatform {
  final urls = <String>[];
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(url);
    return true;
  }
}

class _Images implements ChatImageLoader {
  int calls = 0;
  @override
  Future<ChatImageData> load(
    String source, {
    Uint8List? cachedBytes,
    ChatImageLoadCancellation? cancellation,
  }) async {
    calls++;
    throw const FormatException('image not available in test');
  }
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  late UrlLauncherPlatform old;
  late _Launcher launcher;
  setUp(() {
    old = UrlLauncherPlatform.instance;
    launcher = _Launcher();
    UrlLauncherPlatform.instance = launcher;
  });
  tearDown(() {
    UrlLauncherPlatform.instance = old;
  });

  Future<void> pump(
    WidgetTester tester,
    Map<String, dynamic> data, {
    double scale = 1,
    Locale locale = const Locale('en'),
    ThemeData? theme,
    _Images? images,
  }) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        locale: locale,
        theme: theme,
        overrides: [
          if (images != null) chatImageLoaderProvider.overrideWithValue(images),
        ],
        child: MediaQuery(
          data: MediaQueryData(
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: Scaffold(
            body: SingleChildScrollView(
              child: UiBlockView(block: parseUiBlock(jsonEncode(data))),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'news source pills open the exact destination with the message opener',
    (tester) async {
      await pump(tester, {
        ...fixtures.news,
        'sources': [
          {
            'title': 'AP report',
            'url': 'https://apnews.com/article/example?q=1',
          },
          {'title': 'Senate', 'url': 'https://www.senat.cz/'},
        ],
      });
      await tester.tap(find.byKey(const ValueKey('news-source-1')));
      await tester.pumpAndSettle();
      expect(launcher.urls, ['https://apnews.com/article/example?q=1']);
      await tester.tap(find.byKey(const ValueKey('news-source-2')));
      await tester.pumpAndSettle();
      expect(launcher.urls.last, 'https://www.senat.cz/');
    },
  );
  testWidgets('news has breaking and update badges but normal has none', (
    tester,
  ) async {
    for (final urgency in ['breaking', 'update', 'normal']) {
      await pump(tester, {
        ...fixtures.news,
        'urgency': urgency,
        'unknown': 'Vote total',
      });
      expect(
        find.byType(NewsStatusPill),
        urgency == 'normal' ? findsNothing : findsOneWidget,
      );
      expect(find.text('Not yet confirmed'), findsOneWidget);
    }
  });
  testWidgets('quote source opens the exact destination', (tester) async {
    await pump(tester, {
      ...fixtures.quote,
      'source': 'AP News',
      'url': 'https://apnews.com/',
    });
    await tester.tap(find.byKey(const ValueKey('quote-source')));
    await tester.pumpAndSettle();
    expect(launcher.urls, ['https://apnews.com/']);
    expect(find.text('Exact words.'), findsOneWidget);
    expect(find.text('— AP'), findsOneWidget);
  });
  for (final language in ['ru', 'en']) {
    testWidgets('news kicker orders and formats $language dates', (
      tester,
    ) async {
      final now = DateTime.now();
      final year = now.year;
      final day = now.month == 1 && now.day == 18 ? 19 : 18;
      for (final previousYear in [false, true]) {
        for (final time in ['', 'T14:30:00+02:00']) {
          final sourceYear = year - (previousYear ? 1 : 0);
          await pump(tester, {
            ...fixtures.news,
            'region': language == 'ru' ? 'Европа' : 'Europe',
            'topic': language == 'ru' ? 'Чехия' : 'Czechia',
            'date': '$sourceYear-01-$day$time',
          }, locale: Locale(language));
          final kicker = find
              .descendant(of: find.byType(UiNews), matching: find.byType(Wrap))
              .first;
          final text = tester
              .widgetList<RichText>(
                find.descendant(of: kicker, matching: find.byType(RichText)),
              )
              .map((w) => w.text.toPlainText())
              .join(' ')
              .replaceAll('\u00a0', ' ');
          final date = language == 'ru'
              ? '$day ЯНВАРЯ${previousYear ? ' $sourceYear\u202fГ.' : ''}'
              : 'JANUARY $day${previousYear ? ', $sourceYear' : ''}';
          expect(
            text,
            language == 'ru'
                ? 'ЕВРОПА · ЧЕХИЯ · $date'
                : 'EUROPE · CZECHIA · $date',
          );
        }
      }
    });
    testWidgets('news $language shows source time only for today', (
      tester,
    ) async {
      final today = DateTime.now();
      final day = DateFormat('yyyy-MM-dd').format(today);
      final yesterday = DateFormat(
        'yyyy-MM-dd',
      ).format(DateTime(today.year, today.month, today.day - 1));
      for (final source in [
        day,
        '${day}T14:30:00+14:00',
        '${yesterday}T14:30:00Z',
      ]) {
        await pump(tester, {
          ...fixtures.news,
          'date': source,
        }, locale: Locale(language));
        final context = tester.element(find.byType(UiNews));
        final formatted = newsDisplayDate(context, source);
        expect(find.text(formatted.toUpperCase()), findsOneWidget);
        if (source == '${day}T14:30:00+14:00') {
          expect(
            formatted,
            '${DateFormat.MMMMd(language).format(today)}, 14:30',
          );
        } else {
          expect(formatted, isNot(contains(':')));
        }
      }
    });
  }
  testWidgets('news kicker dots stay with preceding text at 390 and 2x', (
    tester,
  ) async {
    await pump(
      tester,
      {
        ...fixtures.news,
        'urgency': 'breaking',
        'region': 'Европа',
        'topic': 'Международное сотрудничество Чехии',
        'date': '${DateTime.now().year}-10-18',
      },
      locale: const Locale('ru'),
      scale: 2,
    );
    final kicker = find
        .descendant(of: find.byType(UiNews), matching: find.byType(Wrap))
        .first;
    final paragraphs = tester.renderObjectList<RenderParagraph>(
      find.descendant(of: kicker, matching: find.byType(RichText)),
    );
    expect(
      tester
          .widgetList<Text>(
            find.descendant(of: kicker, matching: find.byType(Text)),
          )
          .first
          .data,
      'СРОЧНО',
    );
    var dots = 0;
    for (final paragraph in paragraphs) {
      final text = paragraph.text.toPlainText();
      for (var i = 0; i < text.length; i++) {
        if (text[i] != '·') continue;
        dots++;
        var previous = i - 1;
        while (previous >= 0 && text[previous].trim().isEmpty) {
          previous--;
        }
        expect(previous, greaterThanOrEqualTo(0));
        final dot = paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: i, extentOffset: i + 1),
            )
            .single;
        final letter = paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: previous, extentOffset: previous + 1),
            )
            .single;
        expect(dot.top, closeTo(letter.top, 0.1));
        expect(dot.left, greaterThan(letter.left));
      }
    }
    expect(dots, 2);
    expect(tester.takeException(), isNull);
  });
  testWidgets('one-line quote has no empty mark row', (tester) async {
    await pump(tester, fixtures.quote);
    expect(tester.getSize(find.byType(UiBlockShell)).height, lessThan(100));
    final quote = tester.getRect(find.text('Exact words.'));
    final mark = tester.getRect(find.text('“'));
    expect(mark.top, closeTo(quote.top, 1));
    expect(mark.right, lessThanOrEqualTo(quote.left));
    await pump(tester, {
      ...fixtures.quote,
      'role': 'Reporter',
      'source': 'AP News',
      'url': 'https://apnews.com/',
      'date': '${DateTime.now().year}-10-18',
    });
    expect(tester.getSize(find.byType(UiBlockShell)).height, lessThan(130));
  });
  testWidgets('quote keeps the name semibold and metadata small and muted', (
    tester,
  ) async {
    await pump(tester, {
      ...fixtures.quote,
      'role': 'Reporter',
      'source': 'AP News',
      'url': 'https://apnews.com/',
      'date': '${DateTime.now().year}-10-18',
    });
    final muted = tester
        .element(find.byType(UiBlockShell))
        .chroma
        .textSecondary;
    final spans = <(String, TextStyle)>[];
    void collect(InlineSpan span, TextStyle parent) {
      if (span is! TextSpan) return;
      final style = parent.merge(span.style);
      if (span.text != null) spans.add((span.text!, style));
      for (final child in span.children ?? <InlineSpan>[]) {
        collect(child, style);
      }
    }

    for (final paragraph in tester.renderObjectList<RenderParagraph>(
      find.byType(RichText),
    )) {
      collect(paragraph.text, const TextStyle());
    }
    final name = spans.singleWhere((s) => s.$1.contains('— AP'));
    expect(name.$2.fontWeight, FontWeight.w600);
    expect(name.$2.fontSize, AppTypography.chatBody.fontSize);
    for (final text in ['Reporter', 'AP News', 'October 18']) {
      final span = spans.singleWhere((s) => s.$1.contains(text));
      expect(span.$2.fontWeight, FontWeight.w400, reason: text);
      expect(span.$2.fontSize, AppTypography.supporting.fontSize, reason: text);
      expect(span.$2.color, muted, reason: text);
    }
  });
  testWidgets('score live and final pills show honest status and tone', (
    tester,
  ) async {
    for (final status in ['live', 'final']) {
      await pump(tester, {
        ...fixtures.score,
        'status': status,
        if (status == 'live') 'minute': '67',
        'home': {'name': 'CD Tenerife', 'score': 2},
        'away': {'name': 'Málaga CF', 'score': 1},
      });
      final badge = tester.widget<NewsStatusPill>(find.byType(NewsStatusPill));
      expect(badge.danger, status == 'live');
      expect(badge.neutral, status == 'final');
      expect(
        find.text(status == 'live' ? 'LIVE · 67′' : 'FINAL'),
        findsOneWidget,
      );
      expect(find.text('2'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
    }
  });
  testWidgets('live minute has one prime and a static filled dot', (
    tester,
  ) async {
    await pump(tester, {...fixtures.score, 'status': 'live', 'minute': '67′'});
    expect(find.text('LIVE · 67′'), findsOneWidget);
    expect(find.byIcon(Icons.circle), findsOneWidget);
  });
  testWidgets('source links work from the keyboard', (tester) async {
    await pump(tester, {
      ...fixtures.quote,
      'source': 'AP News',
      'url': 'https://apnews.com/',
    });
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(launcher.urls, ['https://apnews.com/']);
  });
  testWidgets('scheduled scores are hidden and kickoff is localized', (
    tester,
  ) async {
    await pump(tester, {
      ...fixtures.score,
      'start': '2026-10-18T18:30:00Z',
      'home': {'name': 'CD Tenerife', 'score': 0},
      'away': {'name': 'Málaga CF', 'score': 0},
    });
    expect(find.text('vs'), findsOneWidget);
    expect(find.text('0'), findsNothing);
    expect(
      tester.widget<NewsStatusPill>(find.byType(NewsStatusPill)).label,
      contains('2026'),
    );
    await pump(tester, {
      ...fixtures.news,
      'date': '2026-10-18',
    }, locale: const Locale('ru'));
    expect(find.textContaining('ОКТ'), findsOneWidget);
  });
  testWidgets('news image waits for consent and reports loader failure', (
    tester,
  ) async {
    final images = _Images();
    await pump(tester, {
      ...fixtures.news,
      'image': 'https://example.org/news.jpg',
    }, images: images);
    expect(images.calls, 0);
    expect(find.byType(AssistantRemoteImage), findsNothing);
    await tester.tap(find.byKey(const ValueKey('news-image')));
    await tester.pumpAndSettle();
    expect(images.calls, 0);
    expect(find.byType(AssistantRemoteImage), findsOneWidget);
    await tester.tap(
      find.byKey(
        const ValueKey(
          'assistant-remote-image-load:https://example.org/news.jpg',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(images.calls, 1);
    expect(find.text('Failed to load image'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('news summary uses inline Markdown and its links open', (
    tester,
  ) async {
    await pump(tester, {
      ...fixtures.news,
      'summary': 'Read **this** [report](https://apnews.com/).',
    });
    expect(
      find.textContaining('Read this', findRichText: true),
      findsOneWidget,
    );
    expect(find.text('report', findRichText: true), findsOneWidget);
    await tester.tap(find.text('report', findRichText: true));
    await tester.pumpAndSettle();
    expect(launcher.urls, ['https://apnews.com/']);
  });
  for (final brightness in Brightness.values) {
    for (final seed in [AccentPresets.defaultSeed, Colors.amber, Colors.cyan]) {
      testWidgets('all blocks wrap at 2x text: ${brightness.name} $seed', (
        tester,
      ) async {
        for (final data in [
          {
            ...fixtures.news,
            'title':
                'Сенат Чехии обсудил новую резолюцию о европейском сотрудничестве',
            'region': 'Европа',
            'urgency': 'breaking',
            'date': '2026-10-18',
            'unknown': 'Точная дата следующего заседания пока не подтверждена.',
            'image': 'https://example.org/news.jpg',
            'points': List.filled(
              6,
              'Ключевой факт с длинным описанием события.',
            ),
            'sources': [
              {'title': 'Senate', 'url': 'https://www.senat.cz/'},
            ],
          },
          {
            ...fixtures.quote,
            'text':
                'A careful statement about the facts that are known so far.',
            'author': 'A reporter with a long full name',
            'role': 'International affairs correspondent',
            'source': 'The Associated Press',
            'url': 'https://apnews.com/',
            'date': '2026-10-18',
          },
          {
            ...fixtures.score,
            'status': 'live',
            'minute': '90+12',
            'home': {
              'name': 'Club Deportivo Tenerife, Santa Cruz de Tenerife',
              'score': 12,
            },
            'away': {'name': 'Málaga Club de Fútbol, Andalucía', 'score': 10},
            'events': [
              {
                'minute': '90+12',
                'side': 'away',
                'kind': 'goal',
                'text': 'A late goal with a long player name',
              },
            ],
          },
        ]) {
          await pump(
            tester,
            data,
            scale: 2,
            theme: AppTheme.fromSeed(seed, brightness),
          );
          expect(find.byType(UiBlockShell), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      });
    }
  }
}

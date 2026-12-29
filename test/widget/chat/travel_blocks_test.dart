// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/data/providers/chat_image_loader.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';
import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import 'travel_fixtures.dart';

class _Launcher extends UrlLauncherPlatform {
  final urls = <Uri>[];
  Future<bool> Function()? result;
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(Uri.parse(url));
    return result == null ? true : result!();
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
    throw const FormatException('test image unavailable');
  }
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  late UrlLauncherPlatform previous;
  late _Launcher launcher;
  setUp(() {
    previous = UrlLauncherPlatform.instance;
    launcher = _Launcher();
    UrlLauncherPlatform.instance = launcher;
  });
  tearDown(() {
    UrlLauncherPlatform.instance = previous;
  });
  Future<void> pump(
    WidgetTester tester,
    Map<String, dynamic> source, {
    Map<String, dynamic> state = const {},
    ValueChanged<Map<String, dynamic>?>? changed,
    bool enabled = true,
    double scale = 1,
    double inset = 0,
    ThemeData? theme,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        theme: theme,
        child: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: Scaffold(
            body: SingleChildScrollView(
              child: Padding(
                padding: EdgeInsets.all(inset),
                child: UiBlockView(
                  key: ValueKey((source, state)),
                  block: parseUiBlock(jsonEncode(source)),
                  initialState: state,
                  onChanged: changed,
                  enabled: enabled,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(390, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  Iterable<InlineSpan> spans(InlineSpan span) sync* {
    yield span;
    if (span is TextSpan) {
      for (final child in span.children ?? <InlineSpan>[]) {
        yield* spans(child);
      }
    }
  }

  Finder dayplanMeta() => find.textContaining('Cruz de Muestra');

  TextSpan mapSpan(WidgetTester tester) => spans(
    tester.widget<Text>(dayplanMeta()).textSpan!,
  ).whereType<TextSpan>().singleWhere((span) => span.text == 'Map');

  Rect mapRect(WidgetTester tester) {
    final meta = dayplanMeta();
    final paragraph = tester.renderObject<RenderParagraph>(meta);
    final text = paragraph.text.toPlainText();
    final start = text.indexOf('Map');
    return paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: start + 3),
        )
        .single
        .toRect()
        .shift(tester.getTopLeft(meta));
  }

  testWidgets('dayplan wrapped meta has no tall widget span', (tester) async {
    phone(tester);
    await pump(tester, travelDayplan, inset: 16);
    final meta = dayplanMeta();
    final paragraph = tester.renderObject<RenderParagraph>(meta);
    final lineHeight =
        tester.widget<Text>(meta).style!.fontSize! *
        tester.widget<Text>(meta).style!.height!;
    for (final span in spans(paragraph.text).whereType<WidgetSpan>()) {
      final child = find.byWidget(span.child);
      expect(tester.getSize(child).height, lessThanOrEqualTo(lineHeight));
    }
  });

  testWidgets('dayplan wrapped meta keeps the plain text line height', (
    tester,
  ) async {
    phone(tester);
    await pump(tester, travelDayplan, inset: 16);
    final meta = dayplanMeta();
    final text = tester.widget<Text>(meta);
    final linkedSize = tester.getSize(meta);
    const plain =
        'Easy trail · 50 min · shoes with good grip · Cruz de Muestra';
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: linkedSize.width,
              child: Text(
                plain,
                key: const ValueKey('plain-meta'),
                style: text.style,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final plainHeight = tester
        .getSize(find.byKey(const ValueKey('plain-meta')))
        .height;
    expect(linkedSize.height, closeTo(plainHeight, 1));
  });

  testWidgets('places paint one subtle divider per row in every expansion', (
    tester,
  ) async {
    phone(tester);
    for (final expanded in <List<int>>[
      [],
      [0],
      [1],
      [0, 1, 2],
    ]) {
      await pump(
        tester,
        travelPlaces,
        inset: 16,
        state: {'expanded': expanded},
      );
      final dividers = tester
          .widgetList<Divider>(find.byType(Divider))
          .toList();
      expect(dividers, hasLength(3));
      final chroma = tester
          .element(find.byKey(const ValueKey('place-row-0')))
          .chroma;
      final rowWidth = tester
          .getSize(find.byKey(const ValueKey('place-row-0')))
          .width;
      var strokes = 0;
      for (final box in find.byType(DecoratedBox).evaluate()) {
        final decoration = (box.widget as DecoratedBox).decoration;
        if (decoration is! BoxDecoration || decoration.border is! Border) {
          continue;
        }
        if ((box.renderObject as RenderBox).size.width < rowWidth) continue;
        final border = decoration.border! as Border;
        for (final side in [border.top, border.bottom]) {
          if (side.style == BorderStyle.solid &&
              side.color == chroma.borderSubtle) {
            strokes++;
          }
        }
      }
      expect(strokes, 3, reason: 'One divider per row; expanded=$expanded');
      for (final divider in dividers) {
        expect(divider.thickness, 1);
        expect(divider.color, chroma.borderSubtle);
      }
    }
  });

  for (final expanded in [false, true]) {
    testWidgets(
      'compact ${expanded ? 'places' : 'place'} actions fit one phone row',
      (tester) async {
        phone(tester);
        await pump(
          tester,
          expanded ? travelPlaces : travelPlace,
          inset: 16,
          state: expanded
              ? {
                  'expanded': [1],
                }
              : const {},
        );
        final top = tester.getCenter(find.text('Route')).dy;
        final chroma = tester.element(find.text('Route')).chroma;
        for (final label in ['Route', 'Map', 'Call', 'Site']) {
          final text = find.text(label);
          expect(tester.widget<Text>(text).style?.fontSize, 13);
          expect(tester.widget<Text>(text).style?.fontWeight, FontWeight.w500);
          expect(tester.getCenter(text).dy, closeTo(top, 1));
          final button = find.ancestor(
            of: text,
            matching: find.byType(TextButton),
          );
          final hit = tester.getRect(button);
          expect(hit.height, greaterThanOrEqualTo(44));
          expect(hit.width, greaterThanOrEqualTo(44));
          final material = find.descendant(
            of: button,
            matching: find.byType(Material),
          );
          final visual = tester.getRect(material);
          expect(visual.height, lessThan(40));
          final style = tester.widget<TextButton>(button).style!;
          expect(
            style.backgroundColor!.resolve({}),
            label == 'Route' ? chroma.accent : chroma.surfaceRaised,
          );
          expect(
            style.side!.resolve({})!.color,
            label == 'Route' ? chroma.accent : chroma.borderSubtle,
          );
          expect(style.textStyle!.resolve({}), isNotNull);
          expect(
            tester
                .widget<Icon>(
                  find.descendant(of: button, matching: find.byType(Icon)),
                )
                .size,
            16,
          );
          // The clear strip above the visible face must still launch the action.
          await tester.tapAt(Offset(hit.center.dx, hit.top + 1));
          await tester.pumpAndSettle();
        }
        expect(launcher.urls, hasLength(4));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'places distance stays at the right edge and long names ellipsize',
    (tester) async {
      phone(tester);
      for (final name in [
        'Plaza',
        'A very long Demoport place name that must fit beside its distance',
      ]) {
        await pump(tester, {
          'type': 'places',
          'items': [
            {'name': name, 'category': 'Evening walk', 'distance': '8 min'},
            {'name': 'Another place'},
          ],
        }, inset: 16);
        final row = tester.getRect(find.byKey(const ValueKey('place-row-0')));
        final distance = tester.getRect(find.text('8 min'));
        expect(
          distance.right,
          closeTo(row.right - UiBlockShell.horizontalInset, 0.1),
        );
        expect(tester.widget<Text>(find.text(name)).maxLines, 1);
        expect(
          tester.widget<Text>(find.text(name)).overflow,
          TextOverflow.ellipsis,
        );
        expect(tester.getRect(find.text(name)).right, lessThan(distance.left));
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('places bounds long distance text without pushing out the name', (
    tester,
  ) async {
    phone(tester);
    const distance = 'A long walk via the coast and the old town';
    await pump(
      tester,
      {
        'type': 'places',
        'items': [
          {
            ...travelPlace,
            'image': 'https://example.org/demoport.jpg',
            'distance': distance,
          },
          {'name': 'Another place'},
        ],
      },
      inset: 16,
      scale: 2,
    );
    expect(tester.takeException(), isNull);
    final row = tester.getRect(find.byKey(const ValueKey('place-row-0')));
    final label = tester.getRect(find.text(distance));
    expect(label.right, closeTo(row.right - UiBlockShell.horizontalInset, 0.1));
    expect(tester.getSize(find.text('La Prueba')).width, greaterThan(0));
    expect(
      tester.widget<Text>(find.text(distance)).overflow,
      TextOverflow.ellipsis,
    );
  });

  testWidgets('dayplan Map flows beside the last words of wrapped metadata', (
    tester,
  ) async {
    phone(tester);
    await pump(tester, travelDayplan, inset: 16);
    final meta = find.textContaining('Cruz de Muestra');
    final paragraph = tester.renderObject<RenderParagraph>(meta);
    final text = paragraph.text.toPlainText();
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(
        baseOffset: text.indexOf('Cruz de Muestra'),
        extentOffset:
            text.indexOf('Cruz de Muestra') + 'Cruz de Muestra'.length,
      ),
    );
    final lastWordY =
        tester.getTopLeft(meta).dy + boxes.last.toRect().center.dy;
    expect(mapRect(tester).center.dy, closeTo(lastWordY, 3));
  });

  testWidgets('dayplan cost shares its supporting meta line', (tester) async {
    await pump(tester, travelDayplan);
    expect(find.text('Café Ejemplar · €12'), findsOneWidget);
    expect(find.text('€12'), findsNothing);
    expect(
      tester.widget<Text>(find.text('Café Ejemplar · €12')).style?.fontWeight,
      FontWeight.w400,
    );
  });

  testWidgets('dayplan Map is an inline accent link with a small icon', (
    tester,
  ) async {
    phone(tester);
    await pump(tester, {
      'type': 'dayplan',
      'items': [
        {
          'time': '09:00',
          'title': 'Breakfast',
          'detail': 'Coffee',
          'place': {'name': 'Café'},
          'cost': '€12',
        },
      ],
    }, inset: 16);
    final icon = find.byIcon(LucideIcons.map);
    expect(tester.widget<Icon>(icon).size, 14);
    final meta = find.textContaining('Coffee · Café · €12');
    expect(meta, findsOneWidget);
    final span = spans(
      tester.widget<Text>(meta).textSpan!,
    ).whereType<TextSpan>().singleWhere((span) => span.text == 'Map');
    expect(span.recognizer, isA<TapGestureRecognizer>());
    expect(span.style!.color, tester.element(meta).chroma.accentInk);
    expect(find.byType(TextButton), findsNothing);
    final paragraph = tester.renderObject<RenderParagraph>(meta);
    final text = paragraph.text.toPlainText();
    final start = text.indexOf('Map');
    final rect = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: start + 3),
        )
        .single
        .toRect()
        .shift(tester.getTopLeft(meta));
    expect(rect.center.dy, closeTo(tester.getCenter(meta).dy, 1));
    await tester.tapAt(rect.center);
    await tester.pumpAndSettle();
    expect(launcher.urls.single.queryParameters['q'], 'Café');
  });

  testWidgets(
    'card actions open route, map, phone and the existing site helper',
    (tester) async {
      await pump(tester, travelPlace);
      for (final label in ['Route', 'Map', 'Call', 'Site']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(launcher.urls, hasLength(4));
      final routeButton = find.ancestor(
        of: find.text('Route'),
        matching: find.byType(TextButton),
      );
      expect(tester.getSize(routeButton).width, lessThan(200));
      expect(tester.getSize(routeButton).height, greaterThanOrEqualTo(44));
      expect(launcher.urls[0].scheme, 'google.navigation');
      expect(
        launcher.urls[0].toString(),
        'google.navigation:q=30.1234%2C-40.5678',
      );
      expect(launcher.urls[1].scheme, 'geo');
      expect(launcher.urls[2].toString(), 'tel:+12025550147');
      expect(launcher.urls[3].toString(), travelPlace['website']);
      expect(find.text('Open until 23:30'), findsOneWidget);
    },
  );
  testWidgets('map links keep their busy guard and disabled state', (
    tester,
  ) async {
    final done = Completer<bool>();
    addTearDown(() {
      if (!done.isCompleted) done.complete(true);
    });
    launcher.result = () => done.future;
    await pump(tester, travelDayplan);
    final tap = mapRect(tester).center;
    await tester.tapAt(tap);
    await tester.tapAt(tap);
    await tester.pump();
    expect(mapSpan(tester).recognizer, isNull);
    await tester.tapAt(tap);
    await tester.pump();
    expect(launcher.urls, hasLength(1));
    done.complete(true);
    await tester.pumpAndSettle();
    expect(mapSpan(tester).recognizer, isNotNull);
    await pump(tester, travelDayplan, enabled: false);
    expect(mapSpan(tester).recognizer, isNull);
    expect(
      mapSpan(tester).style!.color,
      tester.element(dayplanMeta()).chroma.textDisabled,
    );
    await tester.tapAt(mapRect(tester).center);
    await tester.pumpAndSettle();
    expect(launcher.urls, hasLength(1));
  });

  testWidgets('dayplan Map exposes a named link and a screen reader tap', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      phone(tester);
      await pump(tester, travelDayplan, inset: 16);
      final nodes = <SemanticsNode>[];
      void visit(SemanticsNode node) {
        nodes.add(node);
        node.visitChildren((child) {
          visit(child);
          return true;
        });
      }

      for (final view in tester.binding.renderViews) {
        visit(view.owner!.semanticsOwner!.rootSemanticsNode!);
      }
      final link = nodes.singleWhere((node) => node.label == 'Map');
      expect(link.getSemanticsData().flagsCollection.isLink, isTrue);
      expect(link.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      link.owner!.performAction(link.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(
        launcher.urls.single.queryParameters['q'],
        '30.2468,-40.1357(Cruz de Muestra)',
      );
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('dayplan Map keeps launch refusal, error and timeout feedback', (
    tester,
  ) async {
    for (final outcome in ['refused', 'error', 'timeout']) {
      launcher.urls.clear();
      launcher.result = () async {
        if (outcome == 'error') throw StateError('test');
        if (outcome == 'timeout') throw TimeoutException('test');
        return false;
      };
      await pump(tester, travelDayplan);
      await tester.tapAt(mapRect(tester).center);
      await tester.pumpAndSettle();
      expect(
        find.text(
          outcome == 'timeout'
              ? 'Opening the app took too long. Check whether it opened.'
              : 'Could not open the app.',
        ),
        findsWidgets,
      );
      expect(launcher.urls, hasLength(outcome == 'timeout' ? 1 : 2));
      expect(mapSpan(tester).recognizer, isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });

  testWidgets('dayplan Map can unmount while a launch is pending', (
    tester,
  ) async {
    final done = Completer<bool>();
    launcher.result = () => done.future;
    await pump(tester, travelDayplan);
    await tester.tapAt(mapRect(tester).center);
    await tester.pumpWidget(const SizedBox.shrink());
    done.completeError(TimeoutException('test'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(launcher.urls, hasLength(1));
  });

  testWidgets(
    'name-only card offers Map and hides absent route, call and site',
    (tester) async {
      await pump(tester, {'type': 'place', 'name': 'Plaza de Muñeco'});
      expect(find.text('Route'), findsNothing);
      expect(find.text('Call'), findsNothing);
      expect(find.text('Site'), findsNothing);
      await tester.tap(find.text('Map'));
      await tester.pumpAndSettle();
      expect(launcher.urls.single.queryParameters['q'], 'Plaza de Muñeco');
    },
  );
  testWidgets(
    'places expand inline, save, restore and collapse without losing rows',
    (tester) async {
      Map<String, dynamic>? saved;
      await pump(tester, travelPlaces, changed: (state) => saved = state);
      await tester.tap(find.byKey(const ValueKey('place-row-1')));
      await tester.pumpAndSettle();
      expect(saved, {
        'expanded': [1],
      });
      expect(find.text('Route'), findsOneWidget);
      expect(find.text('Plaza de Muñeco'), findsOneWidget);
      expect(find.text('Auditorio de Demoport'), findsOneWidget);
      await pump(tester, travelPlaces, state: saved!);
      expect(find.text('Call'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('place-row-1')));
      await tester.pumpAndSettle();
      expect(find.text('Call'), findsNothing);
      await pump(
        tester,
        travelPlaces,
        state: {
          'expanded': [1],
        },
        enabled: false,
      );
      await tester.tap(find.text('Call'));
      await tester.pumpAndSettle();
      expect(launcher.urls, isEmpty);
    },
  );
  testWidgets('dayplan shows travel legs, cost, and a working place map', (
    tester,
  ) async {
    await pump(tester, travelDayplan);
    // A value kicker keeps its case; only label kickers are uppercased.
    expect(find.text('≈ 7 h'), findsOneWidget);
    expect(find.text('40 min · XX-00'), findsOneWidget);
    expect(find.text('Café Ejemplar · €12'), findsOneWidget);
    await tester.tapAt(mapRect(tester).center);
    await tester.pumpAndSettle();
    expect(
      launcher.urls.single.queryParameters['q'],
      '30.2468,-40.1357(Cruz de Muestra)',
    );
  });
  testWidgets(
    'weather shows C/F, chance of rain and all eleven condition icons',
    (tester) async {
      const expectedIcons = {
        'clear': LucideIcons.sun,
        'partly': LucideIcons.cloudSun,
        'cloudy': LucideIcons.cloud,
        'rain': LucideIcons.cloudRain,
        'showers': LucideIcons.cloudDrizzle,
        'storm': LucideIcons.cloudLightning,
        'snow': LucideIcons.snowflake,
        'fog': LucideIcons.cloudFog,
        'wind': LucideIcons.wind,
        'night-clear': LucideIcons.moon,
        'night-cloudy': LucideIcons.cloudMoon,
      };
      for (final condition in UiWeatherCondition.values) {
        await pump(tester, {
          ...travelWeather,
          'unit': 'F',
          'hourly': [],
          'daily': [],
          'now': {'temp': 75, 'condition': condition.code},
        });
        expect(find.text('75°F'), findsOneWidget);
        expect(find.byIcon(expectedIcons[condition.code]!), findsOneWidget);
      }
      await pump(tester, travelWeather);
      expect(find.text('60%'), findsOneWidget);
      expect(find.text('Feels like 25°C'), findsOneWidget);
      expect(find.text('Wind speed: 18 km/h'), findsOneWidget);
    },
  );
  testWidgets('launch failure and timeout give different visible messages', (
    tester,
  ) async {
    for (final timeout in [false, true]) {
      launcher.result = () async {
        if (timeout) throw TimeoutException('test');
        return false;
      };
      await pump(tester, travelPlace);
      await tester.tap(find.text('Route'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          timeout
              ? 'Opening the app took too long. Check whether it opened.'
              : 'Could not open the app.',
        ),
        findsWidgets,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });
  testWidgets(
    'remote images wait for a tap and show the standard retry state',
    (tester) async {
      final loader = _Images();
      await tester.pumpWidget(
        createTestApp(
          overrides: [chatImageLoaderProvider.overrideWithValue(loader)],
          child: Scaffold(
            body: SingleChildScrollView(
              child: UiBlockView(
                block: parseUiBlock(jsonEncode(travelFixtures['place_remote'])),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loader.calls, 0);
      expect(find.byType(AssistantRemoteImage), findsOneWidget);
      await tester.tap(
        find.byKey(
          const ValueKey(
            'assistant-remote-image-load:https://example.org/demoport.jpg',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loader.calls, 1);
      expect(find.text('Failed to load image'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);
    },
  );
  testWidgets('keyboard expands a row and activates its Map action', (
    tester,
  ) async {
    await pump(tester, travelPlaces);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Map'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(launcher.urls, isNotEmpty);
  });
  testWidgets(
    'layouts keep working with large text, both themes and all eight accents',
    (tester) async {
      tester.view.physicalSize = const Size(390, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      for (final brightness in Brightness.values) {
        for (final accent in AccentPresets.all.map((preset) => preset.color)) {
          for (final fixture in travelFixtures.values) {
            await pump(
              tester,
              fixture,
              scale: 2,
              theme: AppTheme.fromSeed(accent, brightness),
            );
            expect(tester.takeException(), isNull);
          }
        }
      }
    },
  );
}

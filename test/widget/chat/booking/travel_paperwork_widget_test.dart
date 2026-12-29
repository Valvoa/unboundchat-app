// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatNowProvider;
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/design_golden_harness.dart';
import 'booking_fixtures.dart';

class _Launcher extends UrlLauncherPlatform {
  final urls = <Uri>[];
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    urls.add(Uri.parse(url));
    return true;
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
    double scale = 1,
    double width = 390,
    bool enabled = true,
    ThemeData? theme,
    Locale locale = const Locale('en'),
    DateTime? now,
  }) async {
    tester.view.physicalSize = Size(width, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    expect(parseUiBlock(jsonEncode(source)), isNot(isA<UiBlockInvalid>()));
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatNowProvider.overrideWithValue(
            now ?? DateTime.utc(2027, 2, 14, 12),
          ),
        ],
        locale: locale,
        theme: theme,
        child: MediaQuery(
          data: MediaQueryData(
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: Scaffold(
            body: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: UiBlockView(
                  block: parseUiBlock(jsonEncode(source)),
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

  for (final entry in {
    '2027-02-14T13:45:00Z': ['Today, 13:45', 'Сегодня, 13:45'],
    '2027-02-15T13:45:00Z': ['Tomorrow, 13:45', 'Завтра, 13:45'],
    '2027-02-22T13:45:00Z': ['Mon, Feb 22 · 13:45', 'пн, 22 февр. · 13:45'],
    '2028-02-15T13:45:00Z': [
      'Tue, Feb 15, 2028 · 13:45',
      'вт, 15 февр. 2028 г. · 13:45',
    ],
    '2027-02-15T13:45:00+01:00': [
      'Tomorrow, 13:45 UTC+1',
      'Завтра, 13:45 UTC+1',
    ],
    '2027-02-15T13:45:00+05:30': [
      'Tomorrow, 13:45 UTC+5:30',
      'Завтра, 13:45 UTC+5:30',
    ],
    '2027-02-15T13:45:00-03:00': [
      'Tomorrow, 13:45 UTC−3',
      'Завтра, 13:45 UTC−3',
    ],
  }.entries) {
    for (var i = 0; i < 2; i++) {
      final locale = ['en', 'ru'][i];
      testWidgets('booking human date ${entry.key} in $locale', (tester) async {
        await pump(tester, {
          'type': 'booking',
          'kind': 'restaurant',
          'title': 'Dinner',
          'start': entry.key,
        }, locale: Locale(locale));
        expect(find.text(entry.value[i]), findsOneWidget);
      });
    }
  }
  testWidgets('booking follows the shared clock across midnight', (
    tester,
  ) async {
    final data = {
      ...bookingFixtures['restaurant']!,
      'start': '2027-02-15T13:45:00Z',
    };
    await pump(tester, data);
    expect(find.text('Tomorrow, 13:45'), findsOneWidget);
    await pump(tester, data, now: DateTime.utc(2027, 2, 15, 0, 1));
    expect(find.text('Today, 13:45'), findsOneWidget);
  });
  testWidgets('flight hides equal airport offsets and the device offset', (
    tester,
  ) async {
    await pump(tester, {
      'type': 'flight',
      'date': '2027-02-15',
      'from': {'code': 'XXA', 'scheduled': '2027-02-15T13:25:00+01:00'},
      'to': {'code': 'XXB', 'scheduled': '2027-02-15T18:05:00+01:00'},
    });
    expect(find.text('Tomorrow'), findsOneWidget);
    expect(find.text('13:25'), findsOneWidget);
    expect(find.text('18:05'), findsOneWidget);
    await pump(tester, {
      'type': 'flight',
      'date': '2027-02-15',
      'from': {'code': 'XXA', 'scheduled': '2027-02-15T13:25:00Z'},
      'to': {'code': 'XXB', 'scheduled': '2027-02-15T18:05:00+01:00'},
    }, locale: const Locale('ru'));
    expect(find.text('Завтра'), findsOneWidget);
    expect(find.text('13:25'), findsOneWidget);
    expect(find.text('18:05 UTC+1'), findsOneWidget);
  });

  testWidgets(
    'booking puts status beside a short title and omits repeated provider',
    (tester) async {
      await pump(tester, {...bookingFixtures['car']!, 'title': 'DemoCar'});
      expect(find.text('DemoCar'), findsOneWidget);
      final title = tester.getRect(find.text('DemoCar'));
      final status = tester.getRect(find.text('Confirmed'));
      expect(status.left, greaterThan(title.right));
      expect((status.center.dy - title.center.dy).abs(), lessThan(5));
      await pump(tester, bookingFixtures['car']!);
      expect(find.text('DemoCar'), findsNothing);
      await pump(tester, {
        ...bookingFixtures['car']!,
        'title': 'DemoCarpet rental',
      });
      expect(find.text('DemoCar'), findsOneWidget);
      await pump(tester, {
        ...bookingFixtures['car']!,
        'provider': 'Other vendor',
      });
      expect(find.text('Other vendor'), findsOneWidget);
    },
  );
  testWidgets('flight keeps terminal gate and seat belt on compact lines', (
    tester,
  ) async {
    await pump(tester, bookingFixtures['flight']!);
    expect(find.text('T4 · Gate C27'), findsOneWidget);
    final seat = tester.getRect(find.text('Seat 27C'));
    final belt = tester.getRect(find.text('Baggage belt 6'));
    expect((seat.top - belt.top).abs(), lessThan(1));
    expect(belt.left, greaterThan(seat.right));
    await pump(tester, bookingFixtures['flight']!, locale: const Locale('ru'));
    expect(find.text('T4 · Выход C27'), findsOneWidget);
  });
  testWidgets(
    'contact rows launch their own destinations with one bottom action group',
    (tester) async {
      await pump(tester, bookingFixtures['contact']!);
      final rows = [
        'Reservations · +44 (20) 7946-0123',
        'hola@example.org',
        'Example Quay, Demo Isle',
        'https://example.org/casa-example',
      ];
      for (final row in rows) {
        await tester.tap(find.text(row));
        await tester.pumpAndSettle();
      }
      expect(launcher.urls.map((url) => url.scheme), [
        'tel',
        'mailto',
        'geo',
        'https',
      ]);
      final lastRow = tester
          .getBottomLeft(find.text('12:00–22:00 · Ask about a terrace table.'))
          .dy;
      for (final label in ['Call', 'WhatsApp', 'Email', 'Map', 'Open']) {
        expect(find.text(label), findsOneWidget);
        expect(tester.getTopLeft(find.text(label)).dy, greaterThan(lastRow));
      }
      expect(
        tester.getTopLeft(find.text('Open')).dy,
        greaterThan(tester.getTopLeft(find.text('Call')).dy),
      );
      expect(tester.getSize(find.byType(UiBlockView)).height, lessThan(320));
    },
  );
  for (final row in {
    'Reservations · +44 (20) 7946-0123': '+44 (20) 7946-0123',
    'hola@example.org': 'hola@example.org',
    'Example Quay, Demo Isle': 'Example Quay, Demo Isle',
  }.entries) {
    testWidgets('contact long press copies ${row.value} with feedback', (
      tester,
    ) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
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
      await pump(tester, bookingFixtures['contact']!);
      await tester.longPress(find.text(row.key));
      await tester.pumpAndSettle();
      expect(copied, row.value);
      expect(launcher.urls, isEmpty);
      expect(find.text('Copied to clipboard'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    });
  }
  testWidgets('disabled contact rows and buttons do not launch or copy', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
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
    await pump(tester, bookingFixtures['contact']!, enabled: false);
    for (final label in [
      'Reservations · +44 (20) 7946-0123',
      'hola@example.org',
      'Example Quay, Demo Isle',
      'https://example.org/casa-example',
      'Call',
      'WhatsApp',
      'Email',
      'Map',
      'Open',
    ]) {
      await tester.tap(find.text(label));
    }
    await tester.longPress(find.text('hola@example.org'));
    expect(copied, isNull);
    expect(launcher.urls, isEmpty);
  });

  testWidgets('short booking title and status share a row without a provider', (
    tester,
  ) async {
    await pump(tester, {
      'type': 'booking',
      'kind': 'restaurant',
      'title': 'Dinner',
      'status': 'pending',
    });
    final title = tester.getRect(find.text('Dinner'));
    final status = tester.getRect(find.text('Pending'));
    expect(status.left, greaterThan(title.right));
    expect((status.center.dy - title.center.dy).abs(), lessThan(5));
  });
  for (final entry in {
    '2027-02-14': ['Today', 'Сегодня'],
    '2027-02-15': ['Tomorrow', 'Завтра'],
    '2027-02-22': ['Mon, Feb 22', 'пн, 22 февр.'],
    '2028-02-15': ['Tue, Feb 15, 2028', 'вт, 15 февр. 2028 г.'],
  }.entries) {
    for (var i = 0; i < 2; i++) {
      testWidgets('flight human date ${entry.key} in ${['en', 'ru'][i]}', (
        tester,
      ) async {
        await pump(tester, {
          'type': 'flight',
          'date': entry.key,
          'from': {'code': 'XXA'},
          'to': {'code': 'XXB'},
        }, locale: Locale(['en', 'ru'][i]));
        expect(find.text(entry.value[i]), findsOneWidget);
      });
    }
  }
  testWidgets('overnight flight labels each local calendar day', (
    tester,
  ) async {
    await pump(tester, {
      'type': 'flight',
      'from': {'code': 'XXA', 'scheduled': '2027-02-15T23:30:00Z'},
      'to': {'code': 'XXB', 'scheduled': '2027-02-16T04:20:00+01:00'},
    });
    expect(find.text('Tomorrow, 23:30'), findsOneWidget);
    expect(find.text('Tue, Feb 16 · 04:20 UTC+1'), findsOneWidget);
  });
  testWidgets('equivalent UTC flight offsets stay hidden', (tester) async {
    await pump(tester, {
      'type': 'flight',
      'from': {'code': 'XXA', 'scheduled': '2027-02-15T13:25:00Z'},
      'to': {'code': 'XXB', 'scheduled': '2027-02-15T18:05:00+00:00'},
    });
    expect(find.text('13:25'), findsOneWidget);
    expect(find.text('18:05'), findsOneWidget);
  });
  testWidgets('each contact phone and email row uses its own destination', (
    tester,
  ) async {
    await pump(tester, {
      'type': 'contact',
      'name': 'Casa Example',
      'phones': [
        {'number': '+44 20 7946 0123'},
        {'number': '+44 7700 900456'},
      ],
      'emails': ['hola@example.org', 'reservations@example.org'],
    });
    for (final text in [
      '+44 20 7946 0123',
      '+44 7700 900456',
      'hola@example.org',
      'reservations@example.org',
    ]) {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }
    expect(launcher.urls.map((url) => url.toString()), [
      'tel:+442079460123',
      'tel:+447700900456',
      'mailto:hola@example.org',
      'mailto:reservations@example.org',
    ]);
    expect(find.text('Call'), findsOneWidget);
    expect(find.text('Email'), findsOneWidget);
  });
  testWidgets('contact rows are keyboard reachable', (tester) async {
    await pump(tester, bookingFixtures['contact']!);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(launcher.urls.single.toString(), 'tel:+442079460123');
  });

  testWidgets('booking copy keeps code verbatim and shows clipboard feedback', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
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
    await pump(tester, bookingFixtures['car']!);
    await tester.tap(find.byKey(const ValueKey('booking-copy')));
    await tester.pumpAndSettle();
    expect(copied, 'EX-00 123');
    expect(find.text('Copied to clipboard'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
  });
  testWidgets('booking Map Call and Open use the existing platform launchers', (
    tester,
  ) async {
    await pump(tester, bookingFixtures['car']!);
    for (final label in ['Map', 'Call', 'Open']) {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    expect(launcher.urls, hasLength(3));
    expect(launcher.urls[0].scheme, 'geo');
    expect(
      launcher.urls[0].queryParameters['q'],
      bookingFixtures['car']!['address'],
    );
    expect(launcher.urls[1].toString(), 'tel:+12025550147');
    expect(launcher.urls[2].toString(), 'https://car-hire.example.com/');
  });
  testWidgets(
    'contact Call WhatsApp Email Map and Open sanitize only destinations',
    (tester) async {
      await pump(tester, bookingFixtures['contact']!);
      for (final label in ['Call', 'WhatsApp', 'Email', 'Map', 'Open']) {
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(launcher.urls.map((url) => url.scheme), [
        'tel',
        'https',
        'mailto',
        'geo',
        'https',
      ]);
      expect(launcher.urls[0].toString(), 'tel:+442079460123');
      expect(launcher.urls[1].toString(), 'https://wa.me/447700900456');
      expect(launcher.urls[2].toString(), 'mailto:hola@example.org');
      expect(launcher.urls[3].queryParameters['q'], 'Example Quay, Demo Isle');
      expect(launcher.urls[4].toString(), 'https://example.org/casa-example');
      expect(find.text('Reservations · +44 (20) 7946-0123'), findsOneWidget);
    },
  );
  testWidgets(
    'flight shows local clocks with distinct offsets and delayed actual warning',
    (tester) async {
      await pump(tester, bookingFixtures['flight']!);
      final scheduled = tester.widget<Text>(find.text('13:25 UTC+1'));
      final actual = tester.widget<Text>(find.text('14:30 UTC+1'));
      expect(scheduled.style!.decoration, TextDecoration.lineThrough);
      expect(
        actual.style!.color,
        tester.element(find.text('14:30 UTC+1')).chroma.warning,
      );
      expect(find.text('18:05 UTC+2'), findsOneWidget);
      expect(find.text('19:10 UTC+2'), findsOneWidget);
      for (final label in [
        'XXA',
        'XXB',
        'Delayed',
        'T4 · Gate C27',
        'Seat 27C',
        'Baggage belt 6',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
    },
  );
  testWidgets(
    'unknown booking status stays absent; disabled actions do nothing',
    (tester) async {
      await pump(tester, {
        'type': 'booking',
        'kind': 'other',
        'title': 'Ticket',
        'url': 'https://example.org/',
      }, enabled: false);
      expect(find.text('unknown'), findsNothing);
      await tester.tap(find.text('Open'));
      expect(launcher.urls, isEmpty);
    },
  );
  for (final brightness in Brightness.values) {
    for (final fixture in bookingFixtures.entries) {
      testWidgets('${fixture.key} wraps at 2x text in ${brightness.name}', (
        tester,
      ) async {
        await pump(
          tester,
          fixture.value,
          scale: 2,
          theme: brightness == Brightness.dark ? AppTheme.dark : AppTheme.light,
        );
        expect(tester.takeException(), isNull);
        expect(find.byType(UiBlockView), findsOneWidget);
      });
    }
  }
  testWidgets('keyboard focus can launch the call action', (tester) async {
    await pump(tester, bookingFixtures['restaurant']!);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(launcher.urls.single.toString(), 'tel:+447700900456');
  });
  for (final brightness in Brightness.values) {
    for (final accent in [AccentPresets.all[5], AccentPresets.all[7]]) {
      testWidgets(
        'all cards wrap with ${brightness.name} ${accent.name} accent and long facts',
        (tester) async {
          for (final width in [390.0, 760.0]) {
            for (final fixture in bookingFixtures.entries) {
              final data = {...fixture.value};
              if (data['type'] == 'booking') {
                data['title'] =
                    'A long reservation title for a family returning a car at the Sample airport';
                data['code'] = 'ABC1234567890123456789012345678901234567';
              }
              if (data['type'] == 'contact') {
                data['name'] =
                    'Casa Example · Restaurant and family celebrations in Example Quay';
              }
              await pump(
                tester,
                data,
                scale: 2,
                width: width,
                theme: AppTheme.fromSeed(accent.color, brightness),
              );
              expect(tester.takeException(), isNull);
            }
          }
        },
      );
    }
  }
  testWidgets('hotel date row labels check-in and check-out with an arrow', (
    tester,
  ) async {
    await pump(tester, {
      'type': 'booking',
      'kind': 'hotel',
      'title': 'Demoport stay',
      'start': '2027-02-15',
      'end': '2027-02-17',
    }, scale: 2);
    expect(
      find.text('Check-in · Tomorrow → Check-out · Wed, Feb 17'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}

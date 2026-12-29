// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/presentation/devices_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';

final _now = DateTime(2026, 11, 3, 12);
List<E2eDeviceRow> _rows(bool fallback) => [
  E2eDeviceRow(
    id: 'current',
    fingerprint: 'ab' * 32,
    current: true,
    name: 'marko-workstation',
    platform: 'linux',
    addedAt: fallback ? null : DateTime(2026, 10, 24),
  ),
  E2eDeviceRow(
    id: 'online',
    fingerprint: 'cd' * 32,
    current: false,
    name: fallback
        ? null
        : 'Pixel 8 with a very long device name that needs flexible width',
    platform: fallback ? null : 'android',
    addedAt: fallback ? null : DateTime(2026, 11, 1),
    lastSeenAt: fallback ? null : _now.subtract(const Duration(minutes: 2)),
  ),
  E2eDeviceRow(
    id: 'offline',
    fingerprint: 'ef' * 32,
    current: false,
    name: fallback ? null : 'MacBook Pro',
    platform: fallback ? null : 'macos',
    addedAt: fallback ? null : DateTime(2025, 4, 12),
    lastSeenAt: fallback ? null : _now.subtract(const Duration(hours: 3)),
  ),
];

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final fallback in [false, true]) {
    for (final brightness in Brightness.values) {
      for (final desktop in [false, true]) {
        final name =
            '${fallback ? 'fallback' : 'profiles'}_${brightness.name}_${desktop ? 'desktop' : 'phone'}';
        testWidgets('devices $name', (tester) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
          tester.view.physicalSize = Size(
            desktop ? 1280 : 412,
            desktop ? 800 : 892,
          );
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final controllerFixture =
              E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
                () => E2eDevicesController((ref) => _Actions(_rows(fallback))),
              );

          const boundary = ValueKey('devices-golden');
          await tester.pumpWidget(
            controllerFixture.scope(
              RepaintBoundary(
                key: boundary,
                child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: AppTheme.fromSeed(
                    AccentPresets.all[0].color,
                    brightness,
                  ),
                  localizationsDelegates:
                      AppLocalizations.localizationsDelegates,
                  supportedLocales: AppLocalizations.supportedLocales,
                  builder: (context, child) => MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(disableAnimations: true),
                    child: child!,
                  ),
                  home: E2eDevicesScreen(
                    controllerProvider: controllerFixture.provider,
                    now: () => _now,
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('This device'), findsOneWidget);
          expect(find.text('ABAB ABAB'), findsOneWidget);
          if (!fallback) {
            expect(find.textContaining('Online · Android'), findsOneWidget);
            expect(
              find.textContaining(
                'Last online 09:00 · macOS · Added Apr 12, 2025',
              ),
              findsOneWidget,
            );
            expect(find.textContaining('Linux · Added Oct 24'), findsOneWidget);
          } else {
            expect(find.text('Device CDCD CDCD'), findsOneWidget);
            expect(find.textContaining('Online'), findsNothing);
          }
          await expectLater(
            find.byKey(boundary),
            matchesGoldenFile('goldens/devices_$name.png'),
          );
          await tester.pumpWidget(const SizedBox());
        });
      }
    }
  }
}

class _Actions implements E2eDeviceActions, E2eTrustedDeviceActions {
  _Actions(this.rows);
  final List<E2eDeviceRow> rows;
  @override
  Future<List<E2eDeviceRow>> load() async => rows;
  @override
  Future<E2eDeviceChange> revoke(String endpoint) async =>
      E2eDeviceChange.unknown;
  @override
  Future<E2eAddAuthority> authority() async => E2eAddAuthority.allowed;
  @override
  Stream<void> get authorityChanges => const Stream.empty();
  @override
  Future<bool> cancellationPending() async => false;
  @override
  Future<bool> closeOffer() async => true;
}

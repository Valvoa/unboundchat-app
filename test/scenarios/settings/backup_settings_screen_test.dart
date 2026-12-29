// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_path_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';

import '../_harness/scenario_harness.dart';
import '../../helpers/design_golden_harness.dart';

const _captureLayouts = bool.fromEnvironment('CAPTURE_BACKUP_LAYOUT');
const _backupBoundary = ValueKey('backup-layout-capture');

void main() {
  setUpAll(loadDesignGoldenFonts);
  group('BackupSettingsScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    for (final factor in DesignGoldenFormFactor.values) {
      for (final brightness in Brightness.values) {
        final size = factor == DesignGoldenFormFactor.mobile
            ? 'phone'
            : 'desktop';
        final mode = brightness == Brightness.light ? 'light' : 'dark';
        testWidgets('backup top $size $mode golden', (tester) async {
          prepareDesignGoldenViewport(tester, factor);
          final (overrides: overrides, db: db) = createTestOverrides();
          addTearDown(db.close);
          await pumpDesignGolden(
            tester,
            home: const BackupSettingsScreen(),
            brightness: brightness,
            formFactor: factor,
            overrides: [
              ...overrides,
              ...streamOverrides(),
              ..._destinationOverrides(),
              comprehensiveBackupInfoProvider.overrideWithValue(
                AsyncData(
                  LastBackupInfo(
                    lastBackupTime: DateTime(2026, 9, 28, 3),
                    lastBackupSizeBytes: 42 * 1024 * 1024,
                    lastTargets: const {BackupTarget.local},
                  ),
                ),
              ),
              backupEncryptionStateProvider.overrideWith(
                _ConfiguredBackupEncryptionNotifier.new,
              ),
            ],
          );
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(BackupSettingsScreen),
            matchesGoldenFile('goldens/backup_${mode}_$size.png'),
          );
        });
      }
    }

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);
      await pumpScreen(
        tester,
        child: const BackupSettingsScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          ..._destinationOverrides(),
          backupEncryptionStateProvider.overrideWith(
            _ConfiguredBackupEncryptionNotifier.new,
          ),
        ],
      );
      expectScreenRendered(tester, screenName: 'BackupSettingsScreen');
      expectNoMissingLocalizationMarkers(
        tester,
        screenName: 'BackupSettingsScreen',
      );
      await tester.scrollUntilVisible(
        find.text(
          'Backups run while the app is open. If one is due while it is '
          'closed, it runs the next time you open the app.',
        ),
        300,
      );
      expect(
        find.text(
          'Backups run while the app is open. If one is due while it is '
          'closed, it runs the next time you open the app.',
        ),
        findsOneWidget,
      );
      await drainAnimations(tester);
    });

    testWidgets('last backup without size or targets has no subtitle', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);
      await pumpScreen(
        tester,
        child: const BackupSettingsScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          ..._destinationOverrides(),
          comprehensiveBackupInfoProvider.overrideWithValue(
            AsyncData(LastBackupInfo(lastBackupTime: DateTime(2026, 9, 28))),
          ),
          backupEncryptionStateProvider.overrideWith(
            _ConfiguredBackupEncryptionNotifier.new,
          ),
        ],
      );
      expect(
        tester.widget<StateCard>(find.byType(StateCard).first).subtitle,
        isNull,
      );
    });

    for (final layout in [
      (width: 411.0, scale: 1.0, locale: 'en', dark: false, desktop: false),
      (width: 360.0, scale: 1.5, locale: 'de', dark: true, desktop: false),
      (width: 411.0, scale: 2.0, locale: 'ar', dark: true, desktop: false),
      (width: 1280.0, scale: 1.0, locale: 'en', dark: false, desktop: true),
    ]) {
      testWidgets('backup destinations fit $layout', (tester) async {
        PlatformUI.debugIsDesktopOverride = layout.desktop;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = Size(layout.width, 891);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        await pumpScreen(
          tester,
          locale: Locale(layout.locale),
          child: Theme(
            data: layout.dark ? AppTheme.dark : AppTheme.light,
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: TextScaler.linear(layout.scale),
                  disableAnimations: true,
                ),
                child: const RepaintBoundary(
                  key: _backupBoundary,
                  child: BackupSettingsScreen(),
                ),
              ),
            ),
          ),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            ..._destinationOverrides(),
            backupEncryptionStateProvider.overrideWith(
              _ConfiguredBackupEncryptionNotifier.new,
            ),
          ],
        );
        expectScreenRendered(
          tester,
          screenName: 'BackupSettingsScreen $layout',
        );
        final l10n = AppLocalizations.of(
          tester.element(find.byType(BackupSettingsScreen)),
        )!;
        expect(
          find.widgetWithText(CtaButton, l10n.restoreFromBackup),
          findsOneWidget,
        );
        await tester.scrollUntilVisible(
          find.text(l10n.backupTargets.toUpperCase()),
          250,
        );
        expect(tester.takeException(), isNull);
        for (final label in [
          l10n.backupTargetLocal,
          if (!layout.desktop) l10n.googleDrive,
          l10n.backupTargetS3,
          l10n.backupTargetNetworkShare,
        ]) {
          final row = find.widgetWithText(SettingsToggleRow, label);
          await tester.scrollUntilVisible(row, 250);
          final target = find.descendant(of: row, matching: find.text(label));
          expect(target, findsOneWidget);
          final rect = tester.getRect(target);
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(layout.width));
        }
        if (_captureLayouts) {
          await _captureBackup(
            tester,
            '${layout.locale}-${layout.width}-${layout.scale}-create',
          );
        }
        for (final provider in [l10n.s3Storage, l10n.networkShare]) {
          final action = find.text(l10n.addBackupDestination(provider));
          await tester.scrollUntilVisible(action, 250);
          final rect = tester.getRect(action);
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(layout.width));
          expect(rect.height, lessThan(300));
          if (layout.desktop) {
            final card = find.ancestor(
              of: action,
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget.runtimeType.toString() == '_RemoteDestinationCard',
              ),
            );
            final button = find
                .ancestor(of: action, matching: find.byType(Interactive))
                .first;
            final cardRect = tester.getRect(card);
            final buttonRect = tester.getRect(button);
            final direction = Directionality.of(tester.element(action));
            final trailingInset = direction == TextDirection.rtl
                ? buttonRect.left - cardRect.left
                : cardRect.right - buttonRect.right;
            // The card's border and existing content padding own this inset.
            expect(trailingInset, closeTo(AppSpacing.m + 1, 0.01));
          }
        }
        if (_captureLayouts) {
          await _captureBackup(
            tester,
            '${layout.locale}-${layout.width}-${layout.scale}-destinations',
          );
        }
        await tester.scrollUntilVisible(
          find.widgetWithText(CtaButton, l10n.restoreFromBackup),
          -250,
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(
          find.widgetWithText(CtaButton, l10n.restoreFromBackup).hitTestable(),
          findsOneWidget,
        );
        if (_captureLayouts) {
          await _captureBackup(
            tester,
            '${layout.locale}-${layout.width}-${layout.scale}-restore',
          );
        }
        await drainAnimations(tester);
      });
    }

    testWidgets(
      'Google Drive failure stays readable and keeps Restore reachable',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = const Size(411, 891);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        await pumpScreen(
          tester,
          child: const BackupSettingsScreen(),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            ..._destinationOverrides(failed: true),
            backupEncryptionStateProvider.overrideWith(
              _ConfiguredBackupEncryptionNotifier.new,
            ),
          ],
        );
        final l10n = AppLocalizations.of(
          tester.element(find.byType(BackupSettingsScreen)),
        )!;
        await tester.scrollUntilVisible(
          find.text(l10n.googleDriveConnectionFailed),
          250,
        );
        expect(find.textContaining('PRIVATE_ERROR_MARKER'), findsNothing);
        expect(find.textContaining('synthetic_stack_frame'), findsNothing);
        final error = tester.getRect(
          find.text(l10n.googleDriveConnectionFailed),
        );
        expect(error.width, greaterThan(200));
        expect(error.height, lessThan(200));
        expect(find.text(l10n.continueWithGoogle), findsOneWidget);
        await tester.scrollUntilVisible(
          find.widgetWithText(CtaButton, l10n.restoreFromBackup),
          -250,
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
      },
    );

    for (final state in [
      const GoogleDriveState(error: BackupErrorType.cloudAuthOutcomeUnknown),
      const GoogleDriveState(
        isConnected: true,
        isLive: true,
        error: BackupErrorType.storageQuotaOutcomeUnknown,
      ),
      const GoogleDriveState(
        error: BackupErrorType.cloudAuthOutcomeUnknown,
        remoteRevocationUnknown: true,
      ),
    ]) {
      testWidgets('Google Drive shows the right uncertainty for ${state.error} '
          'with revocation ${state.remoteRevocationUnknown}', (tester) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        await pumpScreen(
          tester,
          child: const BackupSettingsScreen(),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            ..._destinationOverrides(driveState: state),
            backupEncryptionStateProvider.overrideWith(
              _ConfiguredBackupEncryptionNotifier.new,
            ),
          ],
        );
        final l10n = AppLocalizations.of(
          tester.element(find.byType(BackupSettingsScreen)),
        )!;
        final expected = state.remoteRevocationUnknown
            ? l10n.backupSignOutRevocationUnknown
            : state.error == BackupErrorType.cloudAuthOutcomeUnknown
            ? l10n.backupFailureReasonCloudAuthUnknown
            : l10n.backupFailureReasonQuotaUnknown;
        await tester.scrollUntilVisible(find.text(expected), 250);
        expect(find.text(expected), findsOneWidget);
        expect(find.text(l10n.googleDriveConnectionFailed), findsNothing);
      });
    }

    testWidgets('a second encryption tap cannot start a parallel transition', (
      tester,
    ) async {
      final encryption = _HangingBackupEncryptionNotifier();
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);

      await pumpScreen(
        tester,
        child: const BackupSettingsScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          ..._destinationOverrides(),
          backupEncryptionStateProvider.overrideWith(() => encryption),
        ],
      );

      final encryptionToggle = find.widgetWithText(
        SettingsToggleRow,
        'Encrypt Backup',
      );
      expect(encryptionToggle, findsOneWidget);

      await tester.tap(encryptionToggle);
      await tester.pump();
      await tester.tap(encryptionToggle, warnIfMissed: false);
      await tester.pump();

      expect(encryption.enableStoredCalls, 1);

      encryption.complete();
      await tester.pump();
      await drainAnimations(tester);
    });
  });
}

class _ConfiguredBackupEncryptionNotifier
    extends BackupEncryptionStateNotifier {
  @override
  BackupEncryptionState build() => const BackupEncryptionState(
    isEncryptionEnabled: true,
    hasEncryptionKey: true,
    isResolved: true,
  );
}

class _HangingBackupEncryptionNotifier extends BackupEncryptionStateNotifier {
  final _transition = Completer<BackupEncryptionUpdateOutcome>();
  int enableStoredCalls = 0;

  @override
  BackupEncryptionState build() => const BackupEncryptionState(
    isEncryptionEnabled: false,
    hasEncryptionKey: true,
    isResolved: true,
  );

  @override
  Future<BackupEncryptionUpdateOutcome> enableStoredEncryption() {
    enableStoredCalls++;
    return _transition.future;
  }

  void complete() {
    _transition.complete(BackupEncryptionUpdateOutcome.succeeded);
  }
}

List<Override> _destinationOverrides({
  bool failed = false,
  GoogleDriveState? driveState,
}) => [
  backupPathProvider.overrideWith(_FixtureBackupPathNotifier.new),
  googleDriveStateProvider.overrideWith(
    () => _FixtureGoogleDriveNotifier(failed: failed, fixture: driveState),
  ),
  s3BackupSnapshotProvider.overrideWith(
    (_) async =>
        const SettingsRemoteBackupSnapshot<S3BackupConfig>(isConnected: false),
  ),
  networkShareBackupSnapshotProvider.overrideWith(
    (_) async => const SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
      isConnected: false,
    ),
  ),
];

class _FixtureGoogleDriveNotifier extends GoogleDriveStateNotifier {
  _FixtureGoogleDriveNotifier({required this.failed, this.fixture});
  final bool failed;
  final GoogleDriveState? fixture;

  @override
  GoogleDriveState build() =>
      fixture ??
      GoogleDriveState(error: failed ? BackupErrorType.cloudAuthFailed : null);
}

Future<void> _captureBackup(WidgetTester tester, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_backupBoundary),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('Backup layout capture was empty.');
      final directory = Directory('build/backup-layout-review');
      await directory.create(recursive: true);
      await File(
        '${directory.path}/$name.png',
      ).writeAsBytes(data.buffer.asUint8List(), flush: true);
    } finally {
      image.dispose();
    }
  });
}

class _FixtureBackupPathNotifier extends BackupPathNotifier {
  @override
  BackupPathState build() => const BackupPathState(
    defaultPath: '/synthetic/backups',
    isLoading: false,
  );
}

// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/settings/data/providers/download_location_provider.dart';
import 'package:unboundchat/features/settings/presentation/widgets/download_location_controls.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/services/file/download_destination_service.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    Future<String?> Function()? picker,
    Future<String> Function()? defaultPath,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          downloadDefaultPathProvider.overrideWith(
            (_) =>
                defaultPath?.call() ?? Future.value('/Downloads/UnboundChat'),
          ),
          downloadFolderPickerProvider.overrideWithValue(
            picker ?? () async => '/custom',
          ),
        ],
        child: const Scaffold(
          body: SettingsCard(children: [DownloadLocationControls()]),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(DownloadLocationControls)),
    );
    await tester.runAsync(
      () => container.read(downloadLocationProvider.future),
    );
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> settleAction(WidgetTester tester) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    await tester.pumpAndSettle();
  }

  testWidgets(
    'choose, ask and reset acknowledge persisted choices',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final container = await pump(tester);
      expect(find.text('/Downloads/UnboundChat'), findsOneWidget);
      expect(find.text('Reset to Default'), findsNothing);
      expect(find.bySemanticsLabel(RegExp('Save downloads to')), findsWidgets);
      await tester.tap(find.text('Save downloads to'));
      await settleAction(tester);
      expect(find.text('/custom'), findsOneWidget);
      expect(find.text('Reset to Default'), findsOneWidget);
      await tester.tap(find.text('Ask where to save each time'));
      await settleAction(tester);
      final row = tester
          .widgetList<SettingsRow>(find.byType(SettingsRow))
          .first;
      expect(row.enabled, false);
      expect(row.onTap, isNull);
      expect(
        container.read(downloadLocationProvider).requireValue.askEveryTime,
        true,
      );
      await tester.tap(find.text('Reset to Default'));
      await settleAction(tester);
      expect(find.text('Reset to Default'), findsNothing);
      final prefs = await SharedPreferences.getInstance();
      expect(
        DownloadLocation.decode(
          prefs.getString(downloadLocationPreferenceKey),
        ).customPath,
        isNull,
      );
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'macOS folder shows default and cannot be selected',
    (tester) async {
      var picks = 0;
      await pump(
        tester,
        picker: () async {
          picks++;
          return '/custom';
        },
      );
      final row = tester
          .widgetList<SettingsRow>(find.byType(SettingsRow))
          .first;
      expect(row.onTap, isNull);
      expect(find.text('/Downloads/UnboundChat'), findsOneWidget);
      await tester.tap(find.text('Save downloads to'));
      expect(picks, 0);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'long folders keep both ends visible and their complete semantic path',
    (tester) async {
      final path = '/home/${List.filled(80, 'nested').join('/')}/Destination';
      await pump(tester, picker: () async => path);
      await tester.tap(find.text('Save downloads to'));
      await settleAction(tester);
      final subtitle = tester
          .widgetList<Text>(find.byType(Text))
          .map((text) => text.data)
          .whereType<String>()
          .singleWhere((text) => text.startsWith('/home/'));
      expect(subtitle, contains('…'));
      expect(subtitle, endsWith('/Destination'));
      final folder = tester
          .widgetList<SettingsRow>(find.byType(SettingsRow))
          .first;
      expect(folder.semanticLabel, contains(path));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'unavailable default path has a visible state and its destination code',
    (tester) async {
      final logs = captureServiceFailureLogs();
      await pump(
        tester,
        defaultPath: () async =>
            throw const DownloadDestinationException(unknown: false),
      );
      expect(find.text("Couldn't load this section"), findsOneWidget);
      expect(logs.join(), contains('ui.render_section.degraded'));
      expect(logs.join(), contains('errorCode=download_location_unavailable'));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'folder picker failure stays visible and logs without exposing paths',
    (tester) async {
      final logs = captureServiceFailureLogs();
      await pump(
        tester,
        picker: () async => throw StateError('private-sentinel'),
      );
      await tester.tap(find.text('Save downloads to'));
      await settleAction(tester);
      expect(find.byType(MaterialBanner), findsOneWidget);
      expect(logs.join(), contains('storage.download_preference.failed'));
      expect(logs.join(), contains('errorCode=download_preference_failed'));
      expect(logs.join(), isNot(contains('private-sentinel')));
      expect(find.text('/Downloads/UnboundChat'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  for (final failure in ['missing', 'read_only', 'full']) {
    testWidgets(
      '$failure destination logs and offers Choose folder without retry',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final root = Directory('build').createTempSync('download-feedback-');
        addTearDown(() => root.deleteSync(recursive: true));
        var picks = 0;
        final container = await pump(
          tester,
          picker: () async {
            picks++;
            return root.path;
          },
        );
        var writes = 0;
        final service = DownloadDestinationService(
          location: () async => DownloadLocation(
            customPath: failure == 'missing'
                ? '${root.path}/missing'
                : root.path,
          ),
          writeBytes: (_, _) async {
            writes++;
            throw FileSystemException(
              'private-sentinel',
              '',
              OSError('refused', failure == 'full' ? 28 : 13),
            );
          },
        );
        Object? refusal;
        await tester.runAsync(() async {
          try {
            await service.saveBytes(Uint8List(0), name: 'private-sentinel.txt');
          } catch (error) {
            refusal = error;
          }
        });
        final unknown = failure != 'missing';
        expect((refusal! as DownloadDestinationException).unknown, unknown);
        final context = tester.element(find.byType(DownloadLocationControls));
        final ref = tester.state<ConsumerState>(
          find.byType(DownloadLocationControls),
        );
        expect(showDownloadLocationError(context, ref.ref, refusal!), true);
        await tester.pumpAndSettle();
        expect(
          find.text(
            unknown
                ? "The save couldn't be confirmed — the file may be missing or incomplete."
                : "Can't save to the chosen folder. Choose another folder or reset to default.",
          ),
          findsOneWidget,
        );
        expect(find.text('Choose folder'), findsOneWidget);
        expect(
          logs.join(),
          contains(
            unknown ? 'storage.download.degraded' : 'storage.download.failed',
          ),
        );
        expect(
          logs.join(),
          contains(
            unknown
                ? 'errorCode=file_save_destination_outcome_unknown'
                : 'errorCode=download_location_unavailable',
          ),
        );
        expect(logs.join(), isNot(contains('private-sentinel')));
        await tester.tap(find.text('Choose folder'));
        await settleAction(tester);
        expect(picks, 1);
        expect(writes, unknown ? 1 : 0);
        expect(
          container.read(downloadLocationProvider).requireValue.customPath,
          root.path,
        );
        expect(
          root.listSync().whereType<File>().where(
            (file) => file.lengthSync() != 0,
          ),
          isEmpty,
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );
  }
  testWidgets(
    'Android reuses destination rows for choosing, asking and resetting a tree',
    (tester) async {
      const tree = 'content://provider/tree/Documents';
      final container = await pump(tester, picker: () async => tree);
      expect(
        find.descendant(
          of: find.byType(SettingsRow).first,
          matching: find.text('Shows a save dialog for every download'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Save downloads to'));
      await settleAction(tester);
      final saved = container.read(downloadLocationProvider).requireValue;
      expect(saved.androidTreeUri, tree);
      expect(saved.customPath, isNull);
      expect(find.text('Reset to Default'), findsOneWidget);
      await tester.tap(find.text('Ask where to save each time'));
      await settleAction(tester);
      expect(
        container.read(downloadLocationProvider).requireValue.askEveryTime,
        true,
      );
      expect(
        container.read(downloadLocationProvider).requireValue.androidTreeUri,
        tree,
      );
      await tester.tap(find.text('Reset to Default'));
      await settleAction(tester);
      expect(
        container.read(downloadLocationProvider).requireValue.androidTreeUri,
        isNull,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}

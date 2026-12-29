// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/backup_progress_dialog.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_progress.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  final l10n = AppLocalizationsEn();

  testWidgets('backup progress announces its live percentage', (tester) async {
    final operation = Completer<void>();
    late BackupProgressCallback report;
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: BackupProgressDialog<void>(
            title: 'Creating backup',
            operation: (callback) {
              report = callback;
              return operation.future;
            },
          ),
        ),
      ),
    );
    report(const BackupProgress(stage: BackupStage.preparing, progress: .5));
    await tester.pump();
    expect(tester.getSemantics(find.byType(PixelProgress)).value, '50%');
  });

  for (final factor in DesignGoldenFormFactor.values) {
    for (final brightness in Brightness.values) {
      final size = factor == DesignGoldenFormFactor.mobile
          ? 'phone'
          : 'desktop';
      final mode = brightness == Brightness.light ? 'light' : 'dark';
      testWidgets('backup progress $size $mode golden', (tester) async {
        prepareDesignGoldenViewport(tester, factor);
        await pumpDesignGolden(
          tester,
          home: Scaffold(
            body: Center(
              child: Dialog(
                child: BackupProgressDialog<void>(
                  title: 'Creating backup',
                  operation: (_) => Completer<void>().future,
                ),
              ),
            ),
          ),
          brightness: brightness,
          formFactor: factor,
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile('goldens/backup_progress_${mode}_$size.png'),
        );
      });
    }
  }

  testWidgets('unknown backup outcome renders unconfirmed copy', (
    tester,
  ) async {
    await _showFailedDialog(
      tester,
      const BackupException(
        'upload outcome unknown',
        BackupErrorType.cloudUploadOutcomeUnknown,
      ),
    );

    expect(find.text(l10n.backupCreationUnconfirmed), findsOneWidget);
    expect(find.text(l10n.unknownError), findsNothing);
  });

  testWidgets('confirmed backup failure keeps generic copy', (tester) async {
    await _showFailedDialog(
      tester,
      const BackupException(
        'upload definitely failed',
        BackupErrorType.cloudUploadFailed,
      ),
    );

    expect(find.text(l10n.unknownError), findsOneWidget);
    expect(find.text(l10n.backupCreationUnconfirmed), findsNothing);
  });

  testWidgets('clean cancellation does not render unconfirmed copy', (
    tester,
  ) async {
    await _showFailedDialog(
      tester,
      const BackupException('cancelled', BackupErrorType.cancelled),
    );

    expect(find.text(l10n.unknownError), findsOneWidget);
    expect(find.text(l10n.backupCreationUnconfirmed), findsNothing);
  });

  testWidgets('cancel is hidden when no cancellation path exists', (
    tester,
  ) async {
    final operation = Completer<void>();

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => showDialog<void>(
                context: context,
                barrierDismissible: false,
                builder: (_) => BackupProgressDialog<void>(
                  title: 'Creating backup',
                  operation: (_) => operation.future,
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Cancel'), findsNothing);

    operation.complete();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'restore progress cannot be dismissed after database replacement starts',
    (tester) async {
      final operation = Completer<RestoreResult>();
      late BackupProgressCallback reportProgress;
      var cancelCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showDialog<RestoreResult>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => BackupProgressDialog<RestoreResult>(
                      title: 'Restoring backup',
                      onCancel: () => cancelCalls++,
                      operation: (onProgress) {
                        reportProgress = onProgress;
                        return operation.future;
                      },
                    ),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel'), findsOneWidget);

      reportProgress(
        const BackupProgress(
          stage: BackupStage.restoringDatabase,
          progress: 0,
          cancellable: false,
        ),
      );
      await tester.pump();

      expect(find.text('Cancel'), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Restoring backup'), findsOneWidget);
      expect(cancelCalls, 0);

      operation.complete(RestoreResult.success());
      await tester.pumpAndSettle();
      expect(find.text('Restoring backup'), findsNothing);
    },
  );

  testWidgets(
    'failure concluded after cancellation remains visible in the dialog',
    (tester) async {
      final operation = Completer<void>();
      var cancelCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      barrierDismissible: false,
                      builder: (_) => BackupProgressDialog<void>(
                        title: 'Creating backup',
                        onCancel: () => cancelCalls++,
                        operation: (_) => operation.future,
                      ),
                    ),
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pump();

      expect(cancelCalls, 1);
      expect(find.text('Creating backup'), findsOneWidget);
      expect(find.text('Cancelling'), findsOneWidget);

      operation.completeError(StateError('upload outcome concluded unknown'));
      await tester.pumpAndSettle();

      expect(find.text('Unknown error'), findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
      expect(find.text('Creating backup'), findsOneWidget);
    },
  );

  testWidgets(
    'success concluded after cancellation is delivered to the caller',
    (tester) async {
      final operation = Completer<String>();
      Future<String?>? dialogResult;

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      dialogResult = showDialog<String>(
                        context: context,
                        barrierDismissible: false,
                        builder: (_) => BackupProgressDialog<String>(
                          title: 'Creating backup',
                          onCancel: () {},
                          operation: (_) => operation.future,
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('Cancelling'), findsOneWidget);

      operation.complete('confirmed-success');
      await tester.pumpAndSettle();

      expect(await dialogResult, 'confirmed-success');
      expect(find.text('Creating backup'), findsNothing);
    },
  );
}

Future<void> _showFailedDialog(
  WidgetTester tester,
  BackupException error,
) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: const [],
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: Scaffold(
            body: ElevatedButton(
              onPressed: () => showDialog<void>(
                context: context,
                barrierDismissible: false,
                builder: (_) => BackupProgressDialog<void>(
                  title: 'Creating backup',
                  operation: (_) =>
                      Future<void>.error(error, StackTrace.current),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

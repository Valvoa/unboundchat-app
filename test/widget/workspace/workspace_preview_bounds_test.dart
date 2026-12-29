// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/data/file_preview_actions.dart';
import 'package:unboundchat/features/workspace/presentation/screens/workspace_file_viewer_screen.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_kind.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text_body.dart';

import '../../fixtures/pdf/pdf_fixtures.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/service_failure_logs.dart';
import '../../helpers/test_app.dart';

class _Viewer extends FileViewerScreen {
  const _Viewer(this.bytes, {required this.name, super.mimeType});
  final Uint8List bytes;
  @override
  final String name;
  @override
  String title(l10n) => name;
  @override
  Future<Uint8List> load(WidgetRef ref) async => bytes;
}

class _Transfers extends Fake implements FilePreviewActions {
  final saved = <Uint8List>[];
  final shared = <Uint8List>[];
  @override
  Future<String?> save({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required String dialogTitle,
  }) async {
    saved.add(bytes);
    return null;
  }

  @override
  Future<void> share({
    required Uint8List bytes,
    required String name,
    required String? mimeType,
    required Rect origin,
  }) async {
    shared.add(bytes);
  }
}

void main() {
  setUp(initTestPreferences);
  Future<_Transfers> pump(
    WidgetTester tester,
    Uint8List bytes,
    String name, {
    String? mime,
  }) async {
    final transfers = _Transfers();
    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: [filePreviewActionsProvider.overrideWithValue(transfers)],
        child: _Viewer(bytes, name: name, mimeType: mime),
      ),
    );
    await tester.pumpAndSettle();
    return transfers;
  }

  for (final name in ['large.txt', 'unknown']) {
    testWidgets(
      'oversized $name fallback respects text cap and exports full bytes',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final bytes = Uint8List(mediaPreviewTextMaximumBytes + 1)
          ..fillRange(0, mediaPreviewTextMaximumBytes + 1, 65);
        for (var i = 31; i < bytes.length; i += 32) {
          bytes[i] = 10;
        }
        final transfers = await pump(tester, bytes, name);
        expect(find.byType(MediaPreviewTextBody), findsNothing);
        expect(
          find.text(
            "There's no preview for this kind of file. Save or share a copy to open it in another app.",
          ),
          findsOneWidget,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('runtime_workspace_preview.degraded'),
              contains('reason=text_byte_limit'),
              contains('errorCode=workspace_too_large'),
              contains('errorRuntimeType=ApplicationError'),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('media-preview-save')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('media-preview-share')));
        await tester.pumpAndSettle();
        expect(transfers.saved.single, same(bytes));
        expect(transfers.shared.single, same(bytes));
      },
    );
  }
  group('a PDF', () {
    // PDFium answers on its own worker isolate, which fake time cannot
    // advance; run the event loop until [done] holds.
    Future<void> settleReal(WidgetTester tester, bool Function() done) async {
      await tester.runAsync(
        () => (() async {
          while (!done()) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
        })().timeout(const Duration(seconds: 10)),
      );
      await tester.pump();
    }

    testWidgets('opens asynchronously with its true page count', (
      tester,
    ) async {
      await pump(tester, pdfTwoPagesDeclaringHundred(), 'report.pdf');
      // Honest loading while the page tree is read: no body, no fallback.
      expect(find.byType(MediaPreviewPdfBody), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      await settleReal(
        tester,
        () => find.byType(MediaPreviewPdfBody).evaluate().isNotEmpty,
      );
      // The outline's `/Count 100` is ignored (chatapp-2rxke).
      expect(find.text('1 of 2'), findsOneWidget);
    });

    for (final (label, bytes, reason) in [
      (
        'unreadable',
        Uint8List.fromList('%PDF-1.7 broken'.codeUnits),
        'unreadable',
      ),
      ('encrypted', pdfWithUserPassword(), 'encrypted'),
    ]) {
      testWidgets('that is $label falls back to sharing and logs why', (
        tester,
      ) async {
        final logs = captureServiceFailureLogs();
        final transfers = await pump(tester, bytes, 'report.pdf');
        const fallback =
            "There's no preview for this kind of file. Save or share a copy to open it in another app.";
        await settleReal(
          tester,
          () => find.text(fallback).evaluate().isNotEmpty,
        );
        expect(find.byType(MediaPreviewPdfBody), findsNothing);
        expect(
          logs,
          contains(
            allOf(
              contains('runtime_workspace_preview.degraded'),
              contains('reason=$reason'),
              contains('kind=pdf'),
              contains('errorCode=chat_preview_invalid'),
            ),
          ),
        );
        await tester.tap(find.byKey(const ValueKey('media-preview-share')));
        await tester.pumpAndSettle();
        expect(transfers.shared.single, same(bytes));
      });
    }
  });

  testWidgets('unknown small text still gets a preview', (tester) async {
    await pump(
      tester,
      Uint8List.fromList('small synthetic text'.codeUnits),
      'unknown',
    );
    expect(find.byType(MediaPreviewTextBody), findsOneWidget);
  });
  testWidgets(
    'wide CSV is bounded, reports truncation and exports original bytes',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final source =
          '${List.generate(256, (i) => 'header$i').join(',')}\na,b,c';
      final bytes = Uint8List.fromList(source.codeUnits);
      final transfers = await pump(tester, bytes, 'wide.csv', mime: 'text/csv');
      final table = tester.widget<CsvTableView>(find.byType(CsvTableView));
      expect(table.rows.every((r) => r.length <= 64), isTrue);
      expect(find.text('Preview truncated'), findsOneWidget);
      expect(
        logs,
        contains(
          allOf(
            contains('runtime_workspace_preview.degraded'),
            contains('reason=csv_cell_limit'),
            contains('errorCode=workspace_too_large'),
            contains('errorRuntimeType=ApplicationError'),
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('media-preview-share')));
      await tester.pumpAndSettle();
      expect(transfers.shared.single, same(bytes));
    },
  );
}

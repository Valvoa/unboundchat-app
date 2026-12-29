// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_preview_route.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_kind.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf_body.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/reduced_motion_test_app.dart';

const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
  direction: HermesMessageDirection.inbound,
  kind: HermesMediaKind.document,
  mimeType: 'application/pdf',
  displayName: 'report.pdf',
  state: HermesMediaAssetState.ready,
  size: 2048,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

final class _Vault implements HermesMediaVaultPort {
  @override
  Future<Uint8List> readVerifiedBytes(HermesMediaAssetVersion version) async =>
      Uint8List.fromList('%PDF-1.7 synthetic'.codeUnits);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('No file action in this fixture');
}

final class _Document implements MediaPreviewPdfDocument {
  _Document(this.pageCount, {this.drawable = true});

  @override
  final int pageCount;

  /// Whether pages come back as bitmaps or as null.
  final bool drawable;
  int disposals = 0;

  @override
  Future<ui.Size?> pageSize(int index) async => const ui.Size(595, 842);

  @override
  Future<ui.Image?> rasterPage(
    int index, {
    double dpi = mediaPreviewPdfDpi,
    int maxEdge = mediaPreviewPdfMaximumEdge,
    int maxPixels = mediaPreviewPdfMaximumPixels,
  }) async {
    if (!drawable) return null;
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawPaint(Paint()..color = const Color(0xFF123456));
    return recorder.endRecording().toImage(1, 1);
  }

  @override
  Future<void> dispose() async => disposals++;
}

/// Answers [opened] (or throws [failure]) once [gate] completes.
final class _Engine implements MediaPreviewPdfEngine {
  _Engine({this.opened, this.failure});

  final _Document? opened;
  final Object? failure;
  final gate = Completer<void>();
  int opens = 0;

  @override
  Future<MediaPreviewPdfDocument> open(Uint8List bytes) async {
    opens++;
    await gate.future;
    if (failure case final failure?) throw failure;
    return opened!;
  }
}

void main() {
  Future<void> pushPreview(WidgetTester tester, _Engine engine) async {
    // Reduced motion: the opening spinner is a static ring, so the test can
    // settle while the engine is still answering.
    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: const [],
        child: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              HermesMediaPreviewRoute.route(
                context: context,
                asset: _asset,
                vault: _Vault(),
                kind: MediaPreviewKind.pdf,
                pdfEngine: engine,
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('the page count arrives asynchronously from the engine', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final document = _Document(2);
    final engine = _Engine(opened: document);
    await pushPreview(tester, engine);

    // Opening is honest about taking time: no body, no fallback yet.
    expect(engine.opens, 1);
    expect(find.byType(MediaPreviewPdfBody), findsNothing);
    expect(
      find.byKey(const ValueKey('hermes-media-preview-unavailable')),
      findsNothing,
    );

    engine.gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(MediaPreviewPdfBody), findsOneWidget);
    expect(find.text('1 of 2'), findsOneWidget);
    expect(
      logs,
      contains(
        allOf(
          contains('hermes_preview.ok'),
          contains('kind=pdf'),
          contains('count=2'),
        ),
      ),
    );

    Navigator.of(tester.element(find.byType(MediaPreviewPdfBody))).pop();
    await tester.pumpAndSettle();
    expect(document.disposals, 1);
  });

  testWidgets('an encrypted PDF falls back to the hand-off and says why', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final engine = _Engine(
      failure: const MediaPreviewPdfOpenException(
        MediaPreviewPdfFailure.encrypted,
      ),
    );
    await pushPreview(tester, engine);
    engine.gate.complete();
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('hermes-media-preview-unavailable')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('hermes-media-preview-hand-off')),
      findsOneWidget,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('chat.preview.degraded'),
          contains('kind=pdf'),
          contains('reason=encrypted'),
          contains('errorCode=chat_preview_invalid'),
        ),
      ),
    );
  });

  testWidgets('an unexpected engine error still ends in the fallback', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final engine = _Engine(failure: StateError('synthetic'));
    await pushPreview(tester, engine);
    engine.gate.complete();
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('hermes-media-preview-unavailable')),
      findsOneWidget,
    );
    expect(
      logs,
      contains(
        allOf(contains('chat.preview.degraded'), contains('reason=unexpected')),
      ),
    );
  });

  testWidgets('a document that opens after the preview closed is disposed', (
    tester,
  ) async {
    final document = _Document(3);
    final engine = _Engine(opened: document);
    await pushPreview(tester, engine);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.pop();
    await tester.pumpAndSettle();
    engine.gate.complete();
    await tester.pumpAndSettle();

    expect(document.disposals, 1);
  });

  testWidgets('an unrenderable first page is logged and handed off', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final engine = _Engine(opened: _Document(2, drawable: false));
    await pushPreview(tester, engine);
    engine.gate.complete();
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('hermes-media-preview-unavailable')),
      findsOneWidget,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('chat.preview.degraded'),
          contains('reason=page_unavailable'),
          contains('page=0'),
        ),
      ),
    );
  });
}

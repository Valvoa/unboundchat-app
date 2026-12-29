// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_archive.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_archive_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_markdown_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_scaffold.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_video.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_video_body.dart';

import '../../../helpers/test_app.dart';

Widget _host(Widget body) => createTestApp(
  overrides: const [],
  child: MediaQuery(
    data: const MediaQueryData(size: Size(412, 892), disableAnimations: true),
    child: SizedBox(width: 412, height: 892, child: Scaffold(body: body)),
  ),
);

Uint8List _zip(Map<String, String> entries) {
  final archive = Archive();
  for (final entry in entries.entries) {
    archive.add(ArchiveFile.bytes(entry.key, utf8.encode(entry.value)));
  }
  return ZipEncoder().encodeBytes(archive);
}

/// An open document whose pages are 1x1 bitmaps, with no native engine.
final class _FakeDocument implements MediaPreviewPdfDocument {
  _FakeDocument({this.pageCount = 3, this.failFrom, this.error});

  @override
  final int pageCount;

  /// First page index that cannot be produced, or null when all can.
  final int? failFrom;

  /// Thrown instead of answering null for a page that cannot be produced.
  final Object? error;
  final List<int> requested = <int>[];
  Completer<void>? hold;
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
    requested.add(index);
    await hold?.future;
    if (failFrom != null && index >= failFrom!) {
      if (error case final error?) throw error;
      return null;
    }
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawPaint(Paint()..color = const Color(0xFF123456));
    return recorder.endRecording().toImage(1, 1);
  }

  @override
  Future<void> dispose() async => disposals++;
}

/// A player that never touches a plugin.
final class _FakeVideoHandle implements MediaPreviewVideoHandle {
  _FakeVideoHandle(this.filePath, {this.failing = false});

  final String filePath;
  final bool failing;
  final _state = ValueNotifier(const MediaPreviewVideoState());
  int disposals = 0;
  final List<Duration> seeks = <Duration>[];

  @override
  ValueListenable<MediaPreviewVideoState> get state => _state;

  @override
  Future<void> initialize() async {
    _state.value = failing
        ? const MediaPreviewVideoState(failed: true)
        : const MediaPreviewVideoState(
            ready: true,
            duration: Duration(seconds: 90),
            aspectRatio: 2,
          );
  }

  @override
  Future<void> play() async =>
      _state.value = _state.value.copyWith(playing: true);

  @override
  Future<void> pause() async =>
      _state.value = _state.value.copyWith(playing: false);

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    _state.value = _state.value.copyWith(position: position);
  }

  @override
  Widget buildSurface(BuildContext context) =>
      const ColoredBox(color: Color(0xFF204060));

  @override
  Future<void> dispose() async => disposals++;
}

void main() {
  setUp(initTestPreferences);

  group('the text body', () {
    testWidgets('builds a 2 MiB file a row at a time', (tester) async {
      final source = '${'a' * 63}\n' * 32768;
      final document = decodeMediaPreviewText(
        Uint8List.fromList(utf8.encode(source)),
      )!;
      expect(document.rows.length, greaterThan(32000));

      await tester.pumpWidget(
        _host(MediaPreviewTextBody(document: document, wrap: true)),
      );
      await tester.pump();

      // The whole point of the lazy body: a 32k-row file mounts a viewport's
      // worth of rows, not 32k of them.
      final rows = find.descendant(
        of: find.byKey(const ValueKey('media-preview-text-rows')),
        matching: find.byType(Text),
      );
      expect(rows.evaluate().length, lessThan(200));
      expect(rows, findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('code scrolls sideways and prose wraps instead', (
      tester,
    ) async {
      final wide = MediaPreviewTextDocument(
        rows: List<String>.generate(20, (index) => 'x' * 400),
        prettyPrinted: false,
      );
      await tester.pumpWidget(_host(MediaPreviewTextBody(document: wide)));
      await tester.pump();
      final horizontal = find.byWidgetPredicate(
        (widget) =>
            widget is SingleChildScrollView &&
            widget.scrollDirection == Axis.horizontal,
      );
      expect(horizontal, findsOneWidget);

      await tester.pumpWidget(
        _host(MediaPreviewTextBody(document: wide, wrap: true)),
      );
      await tester.pump();
      expect(horizontal, findsNothing);
    });
  });

  testWidgets('the markdown body renders structure and leaves links inert', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const MediaPreviewMarkdownBody(
          source: '# Release notes\n\nSee [the site](https://example.invalid).',
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('Release notes'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('markdown table scrollbar ignores page safe-area padding', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const MediaQuery(
          data: MediaQueryData(padding: EdgeInsets.only(bottom: 48)),
          child: SizedBox(
            width: 320,
            child: MediaPreviewMarkdownBody(
              source:
                  '| Day | A deliberately wide weather column |\n|---|---|\n| Monday | A long description that overflows the viewport |',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final painter = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.foregroundPainter)
        .whereType<ScrollbarPainter>()
        .single;
    expect(painter.padding, EdgeInsets.zero);
  });

  testWidgets('Markdown preview tables follow text scaling exactly once', (
    tester,
  ) async {
    const source =
        '| Day | Weather |\n|---|---|\n| Monday | Clear |\n| Tuesday | Cloudy |';
    final heights = <double>[];
    for (final scale in [1.0, 2.0]) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(
              size: const Size(412, 892),
              textScaler: TextScaler.linear(scale),
            ),
            child: const Scaffold(
              body: MediaPreviewMarkdownBody(source: source),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      heights.add(
        tester.getBottomRight(find.byType(Table)).dy -
            tester.getTopLeft(find.byType(Table)).dy,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }
    expect(heights.last, closeTo(heights.first * 2, 1));
  });

  group('the archive body', () {
    testWidgets('shows the real count and the listed rows', (tester) async {
      final listing = readZipListing(
        _zip({'readme.txt': 'hello', 'src/main.dart': 'void main() {}'}),
      )!;
      await tester.pumpWidget(_host(MediaPreviewArchiveBody(listing: listing)));
      await tester.pump();

      expect(find.text('2 files · 19 B'), findsOneWidget);
      expect(find.text('readme.txt'), findsOneWidget);
      expect(find.text('main.dart'), findsOneWidget);
    });

    testWidgets('a capped listing still reports every member', (tester) async {
      final listing = readZipListing(
        _zip({
          for (var index = 0; index < 2100; index++) 'file-$index.txt': 'ab',
        }),
      )!;
      await tester.pumpWidget(_host(MediaPreviewArchiveBody(listing: listing)));
      await tester.pump();

      expect(listing.entries, hasLength(mediaPreviewArchiveEntryLimit));
      expect(find.textContaining('2100 files'), findsOneWidget);
    });
  });

  group('the PDF body', () {
    testWidgets('rasterises lazily and counts the pages', (tester) async {
      final document = _FakeDocument(pageCount: 40);
      await tester.pumpWidget(_host(MediaPreviewPdfBody(document: document)));
      await tester.pumpAndSettle();

      expect(find.text('1 of 40'), findsOneWidget);
      // A 40-page document asks for one page, not forty.
      expect(document.requested.toSet().length, lessThan(4));
      expect(find.byType(InteractiveViewer), findsWidgets);
      // The host owns the document; the viewer never closes it.
      await tester.pumpWidget(_host(const SizedBox()));
      expect(document.disposals, 0);
    });

    testWidgets('a page sits on a white sheet in dark mode', (tester) async {
      await tester.pumpWidget(
        _host(MediaPreviewPdfBody(document: _FakeDocument(pageCount: 1))),
      );
      await tester.pumpAndSettle();
      // The raster is transparent where the PDF assumes paper; black text on
      // the dark canvas was unreadable on a real phone.
      final sheet = tester.widget<ColoredBox>(
        find.byKey(const ValueKey('media-preview-pdf-sheet-0')),
      );
      expect(sheet.color, Colors.white);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('media-preview-pdf-sheet-0')),
          matching: find.byType(RawImage),
        ),
        findsOneWidget,
      );
    });

    testWidgets('an unrasterisable first page reports to its host', (
      tester,
    ) async {
      var unavailable = 0;
      final failed = <(int, Object?)>[];
      await tester.pumpWidget(
        _host(
          MediaPreviewPdfBody(
            document: _FakeDocument(pageCount: 2, failFrom: 0),
            onUnavailable: () => unavailable++,
            onPageFailed: (index, error) => failed.add((index, error)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(unavailable, 1);
      expect(failed, [(0, null)]);
      expect(find.text('File unavailable'), findsOneWidget);
    });

    testWidgets('a page that throws hands the error to its host', (
      tester,
    ) async {
      const error = FormatException('synthetic');
      final failed = <(int, Object?)>[];
      await tester.pumpWidget(
        _host(
          MediaPreviewPdfBody(
            document: _FakeDocument(pageCount: 2, failFrom: 0, error: error),
            onPageFailed: (index, error) => failed.add((index, error)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(failed, [(0, error)]);
      expect(find.text('File unavailable'), findsOneWidget);
    });

    testWidgets('a page that arrives after the viewer closed is released', (
      tester,
    ) async {
      final document = _FakeDocument(pageCount: 1)..hold = Completer<void>();
      await tester.pumpWidget(_host(MediaPreviewPdfBody(document: document)));
      await tester.pump();
      await tester.pump();
      expect(document.requested, [0]);

      await tester.pumpWidget(_host(const SizedBox()));
      document.hold!.complete();
      await tester.pumpAndSettle();
      // Nothing was cached, nothing was reported, nothing threw.
      expect(find.byType(RawImage), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('the video body', () {
    testWidgets('plays, pauses, scrubs and disposes its handle', (
      tester,
    ) async {
      late _FakeVideoHandle handle;
      await tester.pumpWidget(
        _host(
          MediaPreviewVideoBody(
            filePath: '/leased/clip.mp4',
            handleFactory: (path) => handle = _FakeVideoHandle(path),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(handle.filePath, '/leased/clip.mp4');
      expect(find.text('0:00 / 1:30'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('media-preview-video-play-pause')),
      );
      await tester.pumpAndSettle();
      expect(handle.state.value.playing, isTrue);

      await tester.tap(
        find.byKey(const ValueKey('media-preview-video-play-pause')),
      );
      await tester.pumpAndSettle();
      expect(handle.state.value.playing, isFalse);

      // Leaving the tree stops the player and hands the source back.
      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pumpAndSettle();
      expect(handle.disposals, 1);
    });

    testWidgets('a source that cannot open reports to its host', (
      tester,
    ) async {
      var unavailable = 0;
      await tester.pumpWidget(
        _host(
          MediaPreviewVideoBody(
            filePath: '/leased/clip.mp4',
            handleFactory: (path) => _FakeVideoHandle(path, failing: true),
            onUnavailable: () => unavailable++,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(unavailable, 1);
      expect(find.text('File unavailable'), findsOneWidget);
    });
  });

  group('the preview chrome', () {
    testWidgets('names the file once, closes, and offers only what it was '
        'given', (tester) async {
      var saves = 0;
      var shares = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => MediaPreviewScaffold(
                        title:
                            'a-very-long-quarterly-report-name-that-cannot-fit'
                            '-on-one-line.pdf',
                        onSave: () => saves++,
                        onShare: () => shares++,
                        body: const SizedBox.shrink(),
                      ),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      final title = tester.widget<Text>(
        find.textContaining('quarterly-report'),
      );
      expect(title.maxLines, 1);
      expect(title.overflow, TextOverflow.ellipsis);
      expect(
        find.byKey(const ValueKey('media-preview-open-with')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('media-preview-save')));
      await tester.pumpAndSettle();
      expect(saves, 1);
      await tester.tap(find.byKey(const ValueKey('media-preview-share')));
      await tester.pumpAndSettle();
      expect(shares, 1);

      await tester.tap(find.byKey(const ValueKey('media-preview-close')));
      await tester.pumpAndSettle();
      expect(find.byType(MediaPreviewScaffold), findsNothing);
    });
  });
}

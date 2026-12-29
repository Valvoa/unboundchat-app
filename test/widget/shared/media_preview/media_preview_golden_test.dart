// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_archive.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_archive_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_kind.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_markdown_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_scaffold.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text_body.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_video.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_video_body.dart';

import '../../../helpers/design_golden_harness.dart';

const _code = '''
{
  "name": "quarterly-report",
  "generated": "2026-09-18T22:52:00Z",
  "rows": [
    {"region": "north", "revenue": 128400, "currency": "EUR"},
    {"region": "south", "revenue": 96250, "currency": "EUR"}
  ]
}
''';

const _markdown = '''
# Release notes

The **preview** now opens inside the app.

- Text, code, JSON and CSV
- Markdown, PDF and zip listings
- Video where the platform has a player

> Nothing is written to disk.

| Kind | Cap |
| --- | --- |
| text | 2 MiB |
| pdf | 32 MiB |
''';

/// A player that never touches a plugin: the golden is of the chrome.
final class _FakeVideoHandle implements MediaPreviewVideoHandle {
  final _state = ValueNotifier(
    const MediaPreviewVideoState(
      ready: true,
      playing: true,
      position: Duration(seconds: 42),
      duration: Duration(minutes: 3, seconds: 17),
      aspectRatio: 16 / 9,
    ),
  );

  @override
  ValueListenable<MediaPreviewVideoState> get state => _state;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> seek(Duration position) async {}

  @override
  Widget buildSurface(BuildContext context) =>
      const ColoredBox(color: Color(0xFF16324F));

  @override
  Future<void> dispose() async {}
}

Uint8List _zip(Map<String, String> entries) {
  final archive = Archive();
  for (final entry in entries.entries) {
    archive.add(ArchiveFile.bytes(entry.key, utf8.encode(entry.value)));
  }
  return ZipEncoder().encodeBytes(archive);
}

Widget _preview(String title, Widget body) => MediaPreviewScaffold(
  title: title,
  onSave: () {},
  onShare: () {},
  body: body,
);

void main() {
  setUpAll(loadDesignGoldenFonts);

  final listing = readZipListing(
    _zip({
      'README.md': 'a' * 1400,
      'lib/main.dart': 'b' * 5200,
      'lib/src/widgets/preview.dart': 'c' * 18000,
      'assets/logo.svg': 'd' * 900,
    }),
  )!;

  final subjects = <String, Widget Function()>{
    'text': () => _preview(
      'quarterly-report.json',
      MediaPreviewTextBody(
        document: decodeMediaPreviewText(
          Uint8List.fromList(utf8.encode(_code)),
          kind: MediaPreviewKind.json,
        )!,
      ),
    ),
    'markdown': () => _preview(
      'release-notes.md',
      const MediaPreviewMarkdownBody(source: _markdown),
    ),
    'archive': () =>
        _preview('sources.zip', MediaPreviewArchiveBody(listing: listing)),
    'video': () => _preview(
      'field-recording-2026-09-18.mp4',
      MediaPreviewVideoBody(
        filePath: '/leased/clip.mp4',
        handleFactory: (_) => _FakeVideoHandle(),
      ),
    ),
  };

  for (final entry in subjects.entries) {
    for (final brightness in Brightness.values) {
      testWidgets('${brightness.name} ${entry.key} preview golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.mobile,
          home: entry.value(),
        );
        await tester.pumpAndSettle();

        await expectLater(
          find.byType(MediaPreviewScaffold),
          matchesGoldenFile(
            'goldens/media_preview_${entry.key}_${brightness.name}.png',
          ),
        );
      });
    }
  }

  testWidgets('the text preview stays legible at double text scale', (
    tester,
  ) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(412, 892),
          textScaler: TextScaler.linear(2),
        ),
        child: subjects['text']!(),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await expectLater(
      find.byType(MediaPreviewScaffold),
      matchesGoldenFile('goldens/media_preview_text_light_scale2.png'),
    );
  });
}

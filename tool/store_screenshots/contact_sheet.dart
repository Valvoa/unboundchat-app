// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'rgb_png.dart';

/// Review artifacts only: each source PNG is shown complete at logical size.
/// Store uploads remain the individual, unaltered full-resolution files.
Future<void> writeStoreContactSheets(
  String output,
  List<Map<String, Object?>> manifest,
) async {
  final groups = <String, List<Map<String, Object?>>>{};
  for (final entry in manifest) {
    final file = entry['file']! as String;
    final segments = file.split('/');
    final group = segments.length == 3
        ? '${segments[0]}/${segments[1]}'
        : '${segments[0]}/feature_graphic';
    groups.putIfAbsent(group, () => []).add(entry);
  }
  for (final group in groups.entries) {
    for (var start = 0; start < group.value.length; start += 2) {
      final entries = group.value.skip(start).take(2).toList();
      final images = <ui.Image>[];
      try {
        for (final entry in entries) {
          final bytes = await File('$output/${entry['file']}').readAsBytes();
          final codec = await ui.instantiateImageCodec(bytes);
          try {
            images.add((await codec.getNextFrame()).image);
          } finally {
            codec.dispose();
          }
        }
        final ratio = switch (group.key.split('/').last) {
          'play_phone' => 3.0,
          'play_tablet7' || 'play_tablet10' => 2.0,
          'ms_desktop' => 1.5,
          _ => 1.0,
        };
        final width = (images.first.width / ratio).round();
        final height = (images.first.height / ratio).round();
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawColor(const ui.Color(0xffeeeeee), ui.BlendMode.src);
        for (var i = 0; i < images.length; i++) {
          final paragraph =
              (ui.ParagraphBuilder(
                      ui.ParagraphStyle(fontFamily: 'Inter', fontSize: 12),
                    )
                    ..pushStyle(ui.TextStyle(color: const ui.Color(0xff111111)))
                    ..addText(entries[i]['file']! as String))
                  .build()
                ..layout(ui.ParagraphConstraints(width: width.toDouble()));
          canvas.drawParagraph(paragraph, ui.Offset(i * width.toDouble(), 4));
          paragraph.dispose();
          canvas.drawImageRect(
            images[i],
            ui.Rect.fromLTWH(
              0,
              0,
              images[i].width.toDouble(),
              images[i].height.toDouble(),
            ),
            ui.Rect.fromLTWH(
              i * width.toDouble(),
              24,
              width.toDouble(),
              height.toDouble(),
            ),
            ui.Paint(),
          );
        }
        final picture = recorder.endRecording();
        final sheet = await picture.toImage(width * images.length, height + 24);
        try {
          final bytes = await encodeStoreRgbPng(sheet);
          final file = File(
            '$output/review/${group.key}/${start ~/ 2 + 1}.png',
          );
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes);
        } finally {
          sheet.dispose();
          picture.dispose();
        }
      } finally {
        for (final image in images) {
          image.dispose();
        }
      }
    }
  }
  final inventory = StringBuffer(
    '# Store screenshots\n\n'
    'Generated upload PNGs; review sheets and fixtures are separate. '
    'A failed capture run leaves a partial set.\n\n'
    '| PNG | Pixels | Bytes |\n'
    '| --- | --- | ---: |\n',
  );
  for (final entry in manifest) {
    final file = entry['file'];
    inventory.writeln(
      '| [$file]($file) | ${entry['width']} × ${entry['height']} | ${entry['bytes']} |',
    );
  }
  await File('$output/contact-list.md').writeAsString(inventory.toString());
}

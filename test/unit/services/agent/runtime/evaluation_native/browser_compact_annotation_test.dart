// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/browser_page_extras.dart';

void main() {
  test(
    'annotation admission preserves compact and frame refs as opaque strings',
    () {
      const token = 'Abcd_efgh-ijklmnopqrst';
      expect(token.length, 22);
      final refs = ['e1_$token', 'f2e19_$token', 'e3'];
      final boxes = parseBrowserAnnotationBoxes({
        'boxes': [
          for (final ref in refs)
            {'ref': ref, 'x': 10, 'y': 10, 'w': 30, 'h': 20},
        ],
      });
      expect(boxes.map((box) => box.ref), refs);
    },
  );

  test('annotation admission rejects malformed or injected compact refs', () {
    final boxes = parseBrowserAnnotationBoxes({
      'boxes': [
        for (final ref in ['e1_short', 'e1_${'a' * 23}', "e1_');evil()//"])
          {'ref': ref, 'x': 10, 'y': 10, 'w': 30, 'h': 20},
      ],
    });
    expect(boxes, isEmpty);
  });

  final root = Platform.environment['UNBOUND_RESEARCH_DENSE_REF_DIRECTORY'];
  test(
    'production painter renders dense Chromium capture with numbered refs',
    () async {
      final boxes = parseBrowserAnnotationBoxes(
        jsonDecode(
          await File('$root/dense-ref-compact-boxes.json').readAsString(),
        ),
      );
      expect(boxes, hasLength(100));
      final result = annotateBrowserScreenshot(
        BrowserImageBytes(
          bytes: Uint8List.fromList(
            await File('$root/dense-ref-compact-raw.jpg').readAsBytes(),
          ),
          mimeType: 'image/jpeg',
          viewport: BrowserAxViewport.parse(
            (jsonDecode(
                  await File(
                    '$root/dense-ref-compact-comparison.json',
                  ).readAsString(),
                )
                as Map)['viewport'],
          ),
        ),
        boxes,
      );
      expect(result.refs, boxes.map((box) => box.ref));
      expect(result.refs.toSet(), hasLength(100));
      expect(result.image.bytes.length, lessThan(8 * 1024 * 1024));
      await File(
        '$root/dense-ref-compact-annotated.jpg',
      ).writeAsBytes(result.image.bytes);
    },
    skip: root == null,
  );
}

// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'unmodified vendor sources match reviewed hashes and bundled modules',
    () {
      final root = Directory('third_party/novnc');
      final hashes =
          jsonDecode(File('${root.path}/SHA256SUMS.json').readAsStringSync())
              as Map<String, dynamic>;
      for (final entry in hashes.entries) {
        expect(
          sha256
              .convert(File('${root.path}/${entry.key}').readAsBytesSync())
              .toString(),
          entry.value,
          reason: entry.key,
        );
      }
      final html = File(
        'assets/agent_code/desktop_viewer.html',
      ).readAsStringSync();
      final mapText = RegExp(
        r'type="importmap">(.*?)</script>',
        dotAll: true,
      ).firstMatch(html)!.group(1)!;
      final modules = (jsonDecode(mapText) as Map)['imports'] as Map;
      for (final path in hashes.keys.where((path) => path.endsWith('.js'))) {
        final bytes = modules['novnc/$path'] as String;
        var original = File('${root.path}/$path').readAsStringSync();
        // Build only rewrites import specifiers, leaving vendor source intact.
        original = original.replaceAllMapped(
          RegExp(r'''((?:from\s+|import\s*)["'])(\.[^"']+)(["'])'''),
          (match) {
            final resolved = File(
              '${root.path}/$path',
            ).absolute.parent.uri.resolve(match[2]!).normalizePath();
            final relative = resolved.path.substring(
              '${root.absolute.path}/'.length,
            );
            return '${match[1]}novnc/$relative${match[3]}';
          },
        );
        expect(
          utf8.decode(base64Decode(bytes.split(',').last)),
          original,
          reason: path,
        );
      }
      expect(html, contains("connect-src 'none'"));
      expect(html, contains("frame-src 'none'"));
      expect(html, contains("worker-src 'none'"));
      expect(html, contains("for (const name of ['copy', 'cut', 'paste'"));
      expect(html, contains('rfb.viewOnly = !control'));
      expect(html, contains('window.desktopClear'));
      expect(
        html,
        isNot(contains('new WebSocket(')),
      ); // Modules are base64; host has no network socket.
      expect(File('third_party/novnc/LICENSE.txt').existsSync(), isTrue);
      expect(
        File('tool/oss_export/novnc-1.7.0-LICENSE.txt').readAsBytesSync(),
        File('third_party/novnc/LICENSE.txt').readAsBytesSync(),
      );
    },
  );
}

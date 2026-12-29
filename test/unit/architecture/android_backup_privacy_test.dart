// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  test(
    'all Android backup transports exclude every private storage domain',
    () {
      const android = 'http://schemas.android.com/apk/res/android';
      final manifest = XmlDocument.parse(
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
      );
      final app = manifest.findAllElements('application').single;
      expect(app.getAttribute('allowBackup', namespace: android), 'false');
      final legacy = XmlDocument.parse(
        File(
          'android/app/src/main/res/xml/backup_rules.xml',
        ).readAsStringSync(),
      );
      final modern = XmlDocument.parse(
        File(
          'android/app/src/main/res/xml/data_extraction_rules.xml',
        ).readAsStringSync(),
      );
      final transports = [
        legacy.rootElement,
        modern.findAllElements('cloud-backup').single,
        modern.findAllElements('device-transfer').single,
      ];
      for (final transport in transports) {
        expect(transport.findElements('include'), isEmpty);
        for (final domain in [
          'root',
          'file',
          'database',
          'sharedpref',
          'external',
          'device_root',
          'device_file',
          'device_database',
          'device_sharedpref',
        ]) {
          expect(
            transport
                .findElements('exclude')
                .any(
                  (rule) =>
                      rule.getAttribute('domain') == domain &&
                      rule.getAttribute('path') == '.',
                ),
            isTrue,
            reason: '${transport.name.local} must exclude all of $domain',
          );
        }
      }
    },
  );
}

// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  test(
    'scheduled notifications have private Android alarm and boot receivers',
    () {
      final schedulingCall = RegExp(
        r'\b(?:zonedSchedule|periodicallyShow\w*)\s*\(',
      );
      final schedulesNotifications = Directory('lib')
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .any((file) => schedulingCall.hasMatch(file.readAsStringSync()));
      if (!schedulesNotifications) return;

      const android = 'http://schemas.android.com/apk/res/android';
      const plugin = 'com.dexterous.flutterlocalnotifications';
      final manifest = XmlDocument.parse(
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
      );
      final application = manifest.findAllElements('application').single;
      for (final receiverName in [
        '$plugin.ScheduledNotificationReceiver',
        '$plugin.ScheduledNotificationBootReceiver',
      ]) {
        final receivers = application
            .findElements('receiver')
            .where(
              (receiver) =>
                  receiver.getAttribute('name', namespace: android) ==
                  receiverName,
            );
        expect(receivers, hasLength(1), reason: '$receiverName is required');
        final receiver = receivers.single;
        expect(receiver.getAttribute('exported', namespace: android), 'false');
        if (receiverName.endsWith('BootReceiver')) {
          final actions = receiver
              .findElements('intent-filter')
              .expand((filter) => filter.findElements('action'))
              .map((action) => action.getAttribute('name', namespace: android));
          expect(
            actions,
            containsAll([
              'android.intent.action.BOOT_COMPLETED',
              'android.intent.action.MY_PACKAGE_REPLACED',
            ]),
          );
        }
      }
      expect(
        manifest.rootElement
            .findElements('uses-permission')
            .map(
              (permission) =>
                  permission.getAttribute('name', namespace: android),
            ),
        contains('android.permission.RECEIVE_BOOT_COMPLETED'),
      );
    },
  );
}

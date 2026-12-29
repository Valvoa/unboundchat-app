import 'dart:io';

import 'package:flutter_local_notifications_linux/src/dbus_wrapper.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // UnboundChat patch (chatapp-bo20t): a failed build must leave the wrapper
  // buildable, or a retried initialization fails on a late final field
  // instead of reporting its real cause. The client connects lazily, so no
  // session bus is needed.
  group('DBus wrapper |', () {
    test('Failed build can be built again', () {
      final DBusWrapper dbus = DBusWrapper();

      expect(
        () => dbus.build(
          destination: 'org.freedesktop.Notifications',
          path: 'not an object path',
        ),
        throwsArgumentError,
      );
      dbus.build(
        destination: 'org.freedesktop.Notifications',
        path: '/org/freedesktop/Notifications',
      );
    });
  }, skip: !Platform.isLinux);
}

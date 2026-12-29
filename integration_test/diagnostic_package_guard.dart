// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Protect the owner's Android app while preserving other platform test targets.
/// Register with setUpAll before any test body can access native app data.
/// [isAndroid] lets host tests exercise the Android check without a device.
Future<void> requireDiagnosticPackage({bool? isAndroid}) async {
  // Flutter's defaultTargetPlatform reports Android in host unit tests.
  if (kIsWeb || !(isAndroid ?? Platform.isAndroid)) return;

  final package = await PackageInfo.fromPlatform();
  expect(
    package.packageName,
    'com.marko.unboundchat.researchdiagnostic',
    reason: 'Android diagnostics must use the separate diagnostic app package.',
  );
}

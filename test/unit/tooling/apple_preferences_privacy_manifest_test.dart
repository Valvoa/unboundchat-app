// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

const _package = 'third_party/shared_preferences_foundation';
const _resource =
    'shared_preferences_foundation/Sources/shared_preferences_foundation/'
    'Resources/PrivacyInfo.xcprivacy';

void main() {
  test(
    'preferences declares both app-only and supported App Group reasons',
    () {
      final document = XmlDocument.parse(
        File('$_package/darwin/$_resource').readAsStringSync(),
      );
      final categories = document
          .findAllElements('key')
          .singleWhere((key) => key.innerText == 'NSPrivacyAccessedAPITypes')
          .nextElementSibling!
          .findElements('dict');
      expect(categories, hasLength(1));
      final category = categories.single;
      final type = category
          .findElements('key')
          .singleWhere((key) => key.innerText == 'NSPrivacyAccessedAPIType')
          .nextElementSibling!;
      expect(type.innerText, 'NSPrivacyAccessedAPICategoryUserDefaults');
      final reasons = category
          .findElements('key')
          .singleWhere(
            (key) => key.innerText == 'NSPrivacyAccessedAPITypeReasons',
          )
          .nextElementSibling!
          .findElements('string')
          .map((value) => value.innerText);
      expect(reasons, unorderedEquals(['CA92.1', '1C8F.1']));
      final tracking = document
          .findAllElements('key')
          .singleWhere((key) => key.innerText == 'NSPrivacyTracking')
          .nextElementSibling!;
      expect(tracking.name.local, 'false');
    },
  );

  test('CocoaPods and SwiftPM include the corrected SDK-owned resource', () {
    final podspec = File(
      '$_package/darwin/shared_preferences_foundation.podspec',
    ).readAsStringSync();
    expect(podspec, contains("s.resource_bundles ="));
    expect(podspec, contains("'$_resource'"));
    final swiftPackage = File(
      '$_package/darwin/shared_preferences_foundation/Package.swift',
    ).readAsStringSync();
    expect(swiftPackage, contains('.process("Resources")'));
    expect(File('$_package/darwin/$_resource').existsSync(), isTrue);
  });
}

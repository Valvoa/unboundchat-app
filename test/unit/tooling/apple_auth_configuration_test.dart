// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/deep_link/deep_link_service.dart';
import 'package:xml/xml.dart';

void main() {
  test('Mac registers the scheme used by desktop OAuth callbacks', () {
    final callback = Uri.parse(DeepLinkService.authCallbackUrl);
    final plist = _document('macos/Runner/Info.plist');
    final registered = plist
        .findAllElements('key')
        .where((key) => key.innerText == 'CFBundleURLSchemes')
        .expand((key) => key.nextElementSibling!.findElements('string'))
        .map((value) => value.innerText);
    expect(registered, contains(callback.scheme));
  });

  test('both native Apple login targets request the Apple ID entitlement', () {
    for (final path in [
      'ios/Runner/Runner.entitlements',
      'macos/Runner/DebugProfile.entitlements',
      'macos/Runner/Release.entitlements',
    ]) {
      final values = _value(_document(path), 'com.apple.developer.applesignin');
      expect(values.name.local, 'array', reason: path);
      expect(values.findElements('string').map((value) => value.innerText), [
        'Default',
      ], reason: path);
    }
  });

  test('Mac development uses only its own Keychain access group', () {
    final groups = _value(
      _document('macos/Runner/DebugProfile.entitlements'),
      'keychain-access-groups',
    );
    expect(groups.name.local, 'array');
    expect(groups.findElements('string').map((value) => value.innerText), [
      r'$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)',
    ]);
  });

  for (final platform in ['ios', 'macos']) {
    test('$platform build and export select the same signing profile', () {
      final export = _document('$platform/ExportOptions.plist');
      final profiles = _value(export, 'provisioningProfiles');
      final bundle = profiles.findElements('key').single.innerText;
      final profile = profiles.findElements('string').single.innerText;
      expect(bundle, 'com.marko.unboundchat');
      expect(profile, isNotEmpty);
      final project = File(
        '$platform/Runner.xcodeproj/project.pbxproj',
      ).readAsStringSync();
      final selectors = RegExp(
        r'"?PROVISIONING_PROFILE_SPECIFIER(?:\[sdk=iphoneos\*\])?"? = "([^"]+)";',
      ).allMatches(project).map((match) => match.group(1));
      expect(selectors, [profile]);
      expect(_value(export, 'teamID').innerText, 'ABCDE12345');
    });
  }
}

XmlDocument _document(String path) =>
    XmlDocument.parse(File(path).readAsStringSync());

XmlElement _value(XmlDocument document, String key) => document
    .findAllElements('key')
    .singleWhere((element) => element.innerText == key)
    .nextElementSibling!;

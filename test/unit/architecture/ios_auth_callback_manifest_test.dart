// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  test('iOS registers app auth callbacks alongside Google sign-in', () {
    final plist = XmlDocument.parse(
      File('ios/Runner/Info.plist').readAsStringSync(),
    );
    final root = plist.findAllElements('dict').first;
    XmlElement valueFor(XmlElement dict, String key) => dict.childElements
        .firstWhere(
          (element) => element.name.local == 'key' && element.innerText == key,
        )
        .nextElementSibling!;
    final types = valueFor(root, 'CFBundleURLTypes').findElements('dict');
    final schemes = types.expand(
      (type) => valueFor(
        type,
        'CFBundleURLSchemes',
      ).findElements('string').map((scheme) => scheme.innerText),
    );
    expect(schemes, contains('unboundchat'));
    expect(
      schemes,
      contains(
        'com.googleusercontent.apps.'
        '000000000000-exampleexampleexampleexampleexa2',
      ),
    );
    // app_links must remain the only URI delivery owner.
    expect(valueFor(root, 'FlutterDeepLinkingEnabled').name.local, 'false');
  });
}

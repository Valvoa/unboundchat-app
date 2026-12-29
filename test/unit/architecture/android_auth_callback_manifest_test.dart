// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

void main() {
  test('Android delivers only the owned auth endpoint to app_links', () {
    const android = 'http://schemas.android.com/apk/res/android';
    final manifest = XmlDocument.parse(
      File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
    );
    final activities = manifest.findAllElements('activity');
    final main = activities.singleWhere(
      (activity) =>
          activity.getAttribute('name', namespace: android) == '.MainActivity',
    );
    expect(main.getAttribute('exported', namespace: android), 'true');
    expect(main.getAttribute('launchMode', namespace: android), 'singleTop');
    final filters = activities
        .expand((activity) => activity.findElements('intent-filter'))
        .where(
          (filter) => filter
              .findElements('action')
              .any(
                (action) =>
                    action.getAttribute('name', namespace: android) ==
                    'android.intent.action.VIEW',
              ),
        );
    expect(filters, hasLength(1));
    final filter = filters.single;
    expect(filter.parentElement, same(main));
    expect(filter.getAttribute('autoVerify', namespace: android), isNull);
    expect(
      filter
          .findElements('action')
          .map((action) => action.getAttribute('name', namespace: android)),
      ['android.intent.action.VIEW'],
    );
    expect(
      filter
          .findElements('category')
          .map((category) => category.getAttribute('name', namespace: android)),
      unorderedEquals([
        'android.intent.category.DEFAULT',
        'android.intent.category.BROWSABLE',
      ]),
    );
    final data = filter.findElements('data').single;
    expect(
      {
        for (final attribute in data.attributes)
          attribute.name.local: attribute.value,
      },
      {'scheme': 'unboundchat', 'host': 'auth-callback', 'path': ''},
    );
    final flutterRouting = main
        .findElements('meta-data')
        .singleWhere(
          (metadata) =>
              metadata.getAttribute('name', namespace: android) ==
              'flutter_deeplinking_enabled',
        );
    expect(flutterRouting.getAttribute('value', namespace: android), 'false');
  });
}

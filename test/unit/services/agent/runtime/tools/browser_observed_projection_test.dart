// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_observed_projection.dart';

void main() {
  const schema = {
    'type': 'array',
    'items': {
      'type': 'object',
      'properties': {
        'name': {'type': 'string'},
        'href': {'type': 'string'},
      },
      'required': ['name'],
    },
  };
  test('distinct stable identities survive repeated accessible names', () {
    final rows = projectBrowserRows(
      [
        {'id': 'a', 'href': 'https://example.com/a', 'name': 'Read more'},
        {'id': 'b', 'href': 'https://example.com/b', 'name': 'Read more'},
        {'id': 'a', 'href': 'https://example.com/a', 'name': 'Read more'},
        {'ref': 'c', 'name': 'Read more'},
        {'ref': 'd', 'name': 'Read more'},
        {'href': 'https://example.com/e', 'name': 'Read more'},
        {'href': 'https://example.com/f', 'name': 'Read more'},
        {'name': 'fallback'},
        {'name': 'fallback'},
        {'id': 'secret', 'name': 'Read more', 'sensitive': true},
      ],
      schema,
      [],
    );
    expect(rows, hasLength(8));
    expect(rows.where((row) => row['name'] == 'fallback'), hasLength(2));
  });
  test('caller exclusions match stable identifiers rather than names', () {
    final rows = [
      {'id': 'a', 'href': 'https://example.com/a', 'name': 'Read more'},
      {'id': 'b', 'href': 'https://example.com/b', 'name': 'Read more'},
    ];
    expect(projectBrowserRows(rows, schema, ['Read more']), hasLength(2));
    expect(projectBrowserRows(rows, schema, ['a']), hasLength(1));
    expect(
      projectBrowserRows(rows, schema, ['https://example.com/b']),
      hasLength(1),
    );
  });
  test('rows without stable identities survive exclusions and duplicates', () {
    final rows = [
      {'name': 'Read more'},
      {'name': 'Read more'},
      {'id': '', 'ref': '', 'href': '', 'name': 'Read more'},
    ];
    expect(projectBrowserRows(rows, schema, ['Read more', '']), [
      {'name': 'Read more'},
      {'name': 'Read more'},
      {'name': 'Read more', 'href': ''},
    ]);
  });
}

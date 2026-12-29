// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/browser_page_data.dart';

void main() {
  final fallback = Uri.parse('https://fallback.example/');
  final capturedAt = DateTime.utc(2026, 7, 3, 1);

  test('parses snapshot payloads from JSON strings', () {
    final payload = jsonEncode({
      'title': 'Checkout',
      'url': 'https://shop.example/cart?step=2',
      'text': 'Your cart',
      'truncated': true,
      'elements': [
        {
          'id': 'e1',
          'kind': 'link',
          'tag': 'a',
          'label': 'Continue shopping',
          'href': 'https://shop.example/products',
        },
        {
          'id': 'e2',
          'kind': 'button',
          'tag': 'button',
          'label': 'Pay now',
          'formId': 'e9',
        },
        {
          'id': 'bad id!',
          'kind': 'button',
          'tag': 'button',
          'label': 'Dropped',
        },
      ],
    });

    final snapshot = parseBrowserPageSnapshot(
      payload: payload,
      sessionId: 's1',
      fallbackUrl: fallback,
      capturedAt: capturedAt,
      statusCode: 403,
    );

    expect(snapshot.title, 'Checkout');
    expect(snapshot.url.host, 'shop.example');
    expect(snapshot.text, 'Your cart');
    expect(snapshot.truncated, isTrue);
    expect(snapshot.statusCode, 403);
    // Element with an unsafe id is dropped rather than sanitized.
    expect(snapshot.elements.map((e) => e.id), ['e1', 'e2']);
    expect(snapshot.elements.first.kind, BrowserElementKind.link);
    expect(snapshot.elements.first.href?.host, 'shop.example');
    expect(snapshot.elements[1].formId, 'e9');
  });

  test('falls back to session url for malformed payloads', () {
    final snapshot = parseBrowserPageSnapshot(
      payload: 'not json',
      sessionId: 's1',
      fallbackUrl: fallback,
      capturedAt: capturedAt,
    );
    expect(snapshot.url, fallback);
    expect(snapshot.elements, isEmpty);
    expect(snapshot.text, isEmpty);
  });

  test('classifies form fields and redacts sensitive current values', () {
    final payload = jsonEncode({
      'url': 'https://shop.example/checkout',
      'truncated': false,
      'fields': [
        {
          'id': 'e1',
          'kind': 'input',
          'tag': 'input',
          'type': 'text',
          'label': 'Search',
          'hasValue': true,
          'value': 'blue shoes',
        },
        {
          'id': 'e2',
          'kind': 'input',
          'tag': 'input',
          'type': 'email',
          'label': 'Email',
          'hasValue': true,
          'value': 'user@example.com',
        },
        {
          'id': 'e3',
          'kind': 'input',
          'tag': 'input',
          'type': 'password',
          'label': 'Password',
          'hasValue': true,
        },
        {
          'id': 'e4',
          'kind': 'input',
          'tag': 'input',
          'type': 'text',
          'autocomplete': 'cc-number',
          'label': 'Card number',
          'hasValue': true,
          'value': '4111 1111 1111 1111',
        },
      ],
    });

    final inspection = parseBrowserFormInspection(
      payload: payload,
      sessionId: 's1',
      fallbackUrl: fallback,
      capturedAt: capturedAt,
    );

    expect(inspection.fieldCount, 4);

    final safe = inspection.fields[0];
    expect(safe.sensitivity, BrowserFormFieldSensitivity.safe);
    expect(safe.currentValue, 'blue shoes');
    expect(safe.currentValueRedacted, isFalse);

    final personal = inspection.fields[1];
    expect(personal.sensitivity, BrowserFormFieldSensitivity.personal);
    expect(personal.sensitive, isTrue);
    expect(personal.currentValue, isNull);
    expect(personal.currentValueRedacted, isTrue);

    final credential = inspection.fields[2];
    expect(credential.sensitivity, BrowserFormFieldSensitivity.credential);
    expect(credential.currentValue, isNull);
    expect(credential.currentValueRedacted, isTrue);

    final payment = inspection.fields[3];
    expect(payment.sensitivity, BrowserFormFieldSensitivity.payment);
    // Even though the page script reported a value, the parser drops it.
    expect(payment.currentValue, isNull);
    expect(payment.currentValueRedacted, isTrue);
  });

  test('parses script action, fill, and link results', () {
    expect(parseBrowserScriptActionResult('{"ok": true}').ok, isTrue);
    final failed = parseBrowserScriptActionResult(
      '{"ok": false, "reason": "element_not_found"}',
    );
    expect(failed.ok, isFalse);
    expect(failed.reason, 'element_not_found');

    final fill = parseBrowserScriptFillResult(
      '{"applied": 2, "failed": ["e7"]}',
    );
    expect(fill.appliedCount, 2);
    expect(fill.failedFieldIds, ['e7']);

    expect(
      parseBrowserScriptLinkHref(
        '{"ok": true, "href": "https://shop.example/next"}',
      ),
      'https://shop.example/next',
    );
    expect(parseBrowserScriptLinkHref('{"ok": false}'), isNull);
  });
}

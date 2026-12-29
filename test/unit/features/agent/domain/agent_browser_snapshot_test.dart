// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/browser_field_sensitivity.dart';

Map<String, Object?> payload() => {
  'doc': 'a' * 32,
  'rev': 1,
  'url': 'https://example.com/cart?token=private',
  'title': 'Cart',
  'viewport': {
    'w': 412,
    'h': 915,
    'dpr': 2,
    'scrollX': 0,
    'scrollY': 0,
    'scrollHeight': 2500,
  },
  'nodes': [
    {
      'ref': 'e1',
      'role': 'textbox',
      'name': 'Password',
      'depth': 0,
      'parent': null,
      'view': 'visible',
      'actionable': true,
      'sensitive': 'credential',
      'value': 'synthetic-password',
    },
  ],
  'frames': <Object>[],
  'scrollRoots': <Object>['e1'],
  'text': '- textbox Password value=synthetic-password',
  'truncated': false,
  'offset': 0,
  'nextOffset': null,
};

void main() {
  test('cached text chunks do not report an empty page', () {
    final map = payload()
      ..['rev'] = 3
      ..['nodes'] = <Object>[]
      ..['frames'] = <Object>[]
      ..['scrollRoots'] = <Object>[]
      ..['isContinuation'] = true
      ..['sourceSnapshotRev'] = 1
      ..['offset'] = 12;
    final json = BrowserAxSnapshot.parse(map, sessionId: 'one').toToolJson();
    expect(json['is_continuation'], true);
    expect(json['source_snapshot_rev'], 1);
    expect(json['offset'], 12);
    expect(json, isNot(contains('node_count')));
    expect(json, isNot(contains('frame_count')));
    expect(json, isNot(contains('scroll_roots')));
  });

  test('a fresh observation still reports real node counts', () {
    final json = BrowserAxSnapshot.parse(
      payload(),
      sessionId: 'one',
    ).toToolJson();
    expect(json['is_continuation'], false);
    expect(json['node_count'], 1);
    expect(json['frame_count'], 0);
    expect(json['scroll_roots'], ['e1']);
  });

  test('one huge virtual grid cannot reject the whole snapshot', () {
    final map = payload();
    (map['nodes'] as List).first['scroll'] = {
      'y': {
        'position': 20000000,
        'max': 50000000,
        'atStart': false,
        'atEnd': false,
      },
    };
    map['pageChanged'] = true;
    final snapshot = BrowserAxSnapshot.parse(map, sessionId: 'one');
    expect(snapshot.nodes.single.scroll?.y?.max, 10000000);
    expect(snapshot.nodes.single.scroll?.y?.position, 10000000);
    expect(snapshot.toToolJson(), isNot(contains('scroll')));
    expect(snapshot.toToolJson()['page_changed'], true);
  });

  test('snapshot retains reader limits, continuation and control facts', () {
    final map = payload();
    (map['nodes'] as List).first
      ..['expanded'] = false
      ..['required'] = true
      ..['format'] = 'YYYY-MM-DD'
      ..['scroll'] = {
        'x': null,
        'y': {'position': 20, 'max': 100, 'atStart': false, 'atEnd': false},
      };
    map['scanLimited'] = true;
    map['contentSignal'] = 'abcdef12';
    map['continuation'] = {
      'doc': 'a' * 32,
      'rev': 1,
      'scope': '|false|true',
      'offset': null,
    };
    final parsed = BrowserAxSnapshot.parse(map, sessionId: 'one');
    expect(parsed.toToolJson()['scan_limited'], true);
    expect(parsed.toToolJson()['content_signal'], 'abcdef12');
    expect(parsed.toToolJson()['continuation'], map['continuation']);
    expect(parsed.nodes.single.states['expanded'], false);
    expect(parsed.nodes.single.states['format'], 'YYYY-MM-DD');
    expect(parsed.nodes.single.scroll?.y?.position, 20);
  });

  test(
    'snapshot admits compact document refs and frame refs without conversion',
    () {
      const token = 'Abcd_efgh-ijklmnopqrst';
      for (final ref in ['e1_$token', 'f2e19_$token']) {
        final map = payload();
        (map['nodes'] as List).first['ref'] = ref;
        map['scrollRoots'] = [ref];
        final parsed = BrowserAxSnapshot.parse(map, sessionId: 'one');
        expect(parsed.nodes.single.ref, ref);
        expect(parsed.scrollRoots, [ref]);
      }
    },
  );
  test(
    'opaque ref predicate rejects oversized and malformed compact tokens',
    () {
      for (final ref in [
        'e1_short',
        'e1_${'a' * 23}',
        "e1_');evil()//",
        'e${'1' * 121}',
      ]) {
        expect(isBrowserOpaqueRef(ref), false);
      }
      expect(isBrowserOpaqueRef('e1'), true);
    },
  );

  test('parser redacts a sensitive value and URL query', () {
    final parsed = BrowserAxSnapshot.parse(payload(), sessionId: 'one');
    expect(parsed.nodes.single.value, '<redacted>');
    expect(parsed.text, isNot(contains('synthetic-password')));
    expect(parsed.toToolJson()['url'], 'https://example.com/cart');
    expect(parsed.scrollRoots, ['e1']);
  });

  test('existing field classifier catches a missed account number', () {
    final map = payload();
    (map['nodes'] as List).first
      ..remove('sensitive')
      ..['name'] = 'Account number'
      ..['fieldName'] = 'account_number';
    final parsed = BrowserAxSnapshot.parse(
      map,
      sessionId: 'one',
      classifyField: classifyBrowserFormField,
    );
    expect(parsed.nodes.single.sensitive, 'payment');
    expect(parsed.nodes.single.value, '<redacted>');
    expect(parsed.text, isNot(contains('synthetic-password')));
  });

  test('parser rejects malformed refs, view, and oversized lists', () {
    for (final change in <void Function(Map<String, Object?>)>[
      (map) => map['doc'] = 'guessable',
      (map) => (map['nodes'] as List).first['ref'] = 'data-ubc-id',
      (map) => (map['nodes'] as List).first['view'] = 'maybe',
      (map) => map['nodes'] = List.filled(3001, const {}),
      (map) => map['scrollRoots'] = ['not a ref'],
    ]) {
      final map = payload();
      change(map);
      expect(
        () => BrowserAxSnapshot.parse(map, sessionId: 'one'),
        throwsFormatException,
      );
    }
  });

  test('action codes and cover detail stay bounded', () {
    final outcome = BrowserActionOutcome.parse({
      'code': 'COVERED',
      'beforeRev': 1,
      'afterRev': 1,
      'url': 'https://example.com/cart?token=private',
      'navigated': false,
      'changedRefs': <Object>[],
      'detail': {'coveredBy': 'e3', 'coveredName': 'Cookies'},
    });
    expect(outcome.code, BrowserActionCode.covered);
    expect(outcome.toToolJson()['url'], 'https://example.com/cart');
    expect(
      () => BrowserActionOutcome.parse({
        'code': 'MAYBE',
        'beforeRev': 0,
        'afterRev': 0,
        'url': 'https://example.com/',
        'navigated': false,
        'changedRefs': <Object>[],
      }),
      throwsFormatException,
    );
  });

  test(
    'action receipt retains input transport and validated scroll end state',
    () {
      final receipt = <String, Object?>{
        'code': 'OK',
        'beforeRev': 1,
        'afterRev': 1,
        'url': 'https://example.com/',
        'navigated': false,
        'changedRefs': <Object>[],
        'input': 'js',
        'movement': {
          'moved': false,
          'position': {
            'y': {'position': 600, 'max': 600, 'atStart': false, 'atEnd': true},
          },
        },
      };
      final action = BrowserActionOutcome.parse(receipt);
      expect(action.toToolJson()['input'], 'js');
      expect(action.movement?['moved'], false);
      expect(
        ((action.movement?['position'] as Map)['y'] as Map)['atEnd'],
        true,
      );
      expect(
        () => BrowserActionOutcome.parse({
          ...receipt,
          'movement': {'moved': 'yes'},
        }),
        throwsFormatException,
      );
    },
  );

  test('effect parser masks preview but keeps private binding fields', () {
    final effect = BrowserEffectClassification.parse({
      'effect': 'transmit',
      'risk': 'payment',
      'method': 'post',
      'action_url_host': 'example.com',
      'action_url': 'https://example.com/pay',
      'enctype': 'application/x-www-form-urlencoded',
      'name': 'Pay now',
      'form_fields_preview': [
        {
          'name': 'card',
          'label': 'Card number',
          'sensitive': 'payment',
          'value': '4111111111111111',
        },
      ],
      'payload_fields': [
        ['card', '4111111111111111'],
      ],
    });
    expect(effect.fields.single['value'], '<redacted>');
    expect(effect.payloadFields.single.last, '4111111111111111');
  });
}

// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_feed.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_labels.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import 'runtime_v2/runtime_session_fixtures.dart';

void main() {
  test(
    'browser rows expose distinct actions without input or opaque refs',
    () async {
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      final names = ['browser_snapshot', 'browser_click', 'browser_type'];
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            for (final name in names)
              call(name, name, {
                'text': 'PRIVATE typed text',
                'ref': 'opaque-ref',
                'approval_token': 'secret-token',
              }),
          ],
        ),
        for (var i = 0; i < names.length; i++)
          toolRow(i + 2, names[i], names[i], 'ok'),
      ], runActive: false);
      final labels = feed.items
          .whereType<RuntimeToolActivityItem>()
          .map((item) => runtimeToolActivityTitle(l10n, item))
          .toList();
      expect(labels, ['Read the page', 'Clicked', 'Filled in a form']);
      for (final label in labels) {
        expect(label, isNot(contains('PRIVATE')));
        expect(label, isNot(contains('opaque-ref')));
        expect(label, isNot(contains('secret-token')));
      }
    },
  );

  test(
    'navigation shows only a valid host, never the raw URL fallback',
    () async {
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      for (final url in [
        'https://user:password@www.example.com/path?secret=abc',
        'PRIVATE typed text',
      ]) {
        final feed = RuntimeActivityFeed.build([
          assistantRow(
            1,
            '',
            calls: [
              call('nav', 'browser_navigate', {'url': url}),
            ],
          ),
          toolRow(2, 'nav', 'browser_navigate', 'ok'),
        ], runActive: false);
        final label = runtimeToolActivityTitle(
          l10n,
          feed.items.single as RuntimeToolActivityItem,
        );
        expect(
          label,
          url.startsWith('https:') ? 'Opened example.com' : 'Browsed the web',
        );
      }
    },
  );

  test('tab and dialog labels use only known action words', () async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    for (final entry in {
      'list': 'Listed tabs',
      'open': 'Opened a tab',
      'switch': 'Switched tab',
      'close': 'Closed a tab',
    }.entries) {
      final feed = RuntimeActivityFeed.build([
        assistantRow(
          1,
          '',
          calls: [
            call('tabs', 'browser_tabs', {
              'action': entry.key,
              'tab_id': 'private-ref',
            }),
          ],
        ),
        toolRow(2, 'tabs', 'browser_tabs', 'ok'),
      ], runActive: false);
      expect(
        runtimeToolActivityTitle(
          l10n,
          feed.items.single as RuntimeToolActivityItem,
        ),
        entry.value,
      );
    }
  });
}

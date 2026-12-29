// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_notification_preview.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/desktop/hermes_desktop_text.dart';
import 'package:flutter/widgets.dart';

void main() {
  // Exact expectations from HermesPreviewPolicyTest.kt's four sanitize tests.
  final vectors =
      <
        ({String name, String input, int cap, String fallback, String expected})
      >[];
  final controls = [
    ...[
      for (var c = 0; c <= 31; c++)
        if (!(c >= 9 && c <= 13) && c < 28) c,
    ],
    ...[
      for (var c = 127; c <= 159; c++)
        if (c != 0x85) c,
    ],
    ...[for (var c = 0x202a; c <= 0x202e; c++) c],
    ...[for (var c = 0x2066; c <= 0x2069; c++) c],
    0x200e,
    0x200f,
    0x061c,
    0x200b,
    0x200c,
    0x200d,
    0x2060,
    0xfeff,
  ];
  for (final c in controls) {
    vectors.add((
      name: 'control $c',
      input: 'A${String.fromCharCode(c)}B',
      cap: 80,
      fallback: 'Generic',
      expected: 'AB',
    ));
  }
  vectors.add((
    name: 'whitespace',
    input: ' \tA\r\n\u0085\u00a0 B\u2028\u2029\u2003C  ',
    cap: 80,
    fallback: 'Generic',
    expected: 'A B C',
  ));
  for (final cap in [40, 80, 160]) {
    final prefix = 'x' * (cap - 1);
    vectors.add((
      name: 'emoji cap $cap',
      input: '$prefix😀z',
      cap: cap,
      fallback: 'Generic',
      expected: '$prefix😀',
    ));
  }
  for (final fallback in ['Generic title', 'Generic line']) {
    vectors.add((
      name: 'empty $fallback',
      input: '\u0000\u0080\u202e\u200b\n ',
      cap: 80,
      fallback: fallback,
      expected: fallback,
    ));
  }
  for (final v in vectors) {
    test('Kotlin sanitize: ${v.name}', () {
      expect(sanitizeHermesDesktopText(v.input, v.cap, v.fallback), v.expected);
    });
  }
  test('truncate then trimEnd; keep whitespace across stripped controls', () {
    expect(sanitizeHermesDesktopText('A B', 2, 'Generic'), 'A');
    expect(sanitizeHermesDesktopText('A \u202eB', 80, 'Generic'), 'A B');
    expect(sanitizeHermesDesktopText('😀\u{e0001}B', 80, 'Generic'), '😀B');
    expect(
      () => sanitizeHermesDesktopText('A', 0, 'Generic'),
      throwsArgumentError,
    );
  });
  test('all locales reuse Android bridge keys and translated media labels', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final copy = lookupAppLocalizations(
        Locale(locale.languageCode, locale.countryCode),
      );
      final strings = hermesDesktopStrings(copy);
      expect(strings['new_message'], copy.hermesNotificationNewMessage);
      for (final kind in ['image', 'video', 'audio', 'voice', 'document']) {
        final preview = HermesNotificationPreview(
          eventClass: 'final',
          title: 'Title',
          sender: '',
          mediaKind: kind,
        );
        expect(
          hermesDesktopText(preview, strings, showContent: true).body,
          strings['media_$kind'],
        );
        expect(
          hermesDesktopText(preview, strings, showContent: false).body,
          copy.hermesNotificationNewMessage,
        );
      }
    }
  });
  test('empty title and unknown media fall back to Android generic copy', () {
    const preview = HermesNotificationPreview(
      eventClass: 'needs_input',
      title: '\u0000',
      sender: '',
      mediaKind: 'unknown',
    );
    final text = hermesDesktopText(preview, {
      'needs_input': 'Needs input',
    }, showContent: true);
    expect(text, (title: 'UnboundChat', body: 'Needs input'));
  });
}

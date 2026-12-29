// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/provider_failover_notice.dart';

void main() {
  const notice = ProviderFailoverNotice(
    fromProvider: 'google',
    toProvider: 'openRouter',
    modelId: 'google/gemini-3.8-flash',
  );

  test('round-trips through message metadata', () {
    final merged = notice.mergeInto(null)!;
    final parsed = ProviderFailoverNotice.fromMetadata(
      jsonDecode(merged) as Map<String, dynamic>,
    );
    expect(parsed?.fromProvider, 'google');
    expect(parsed?.toProvider, 'openRouter');
    expect(parsed?.modelId, 'google/gemini-3.8-flash');
  });

  test('keeps existing metadata and never overwrites a non-object', () {
    final merged = notice.mergeInto('{"researchLog":"kept"}')!;
    expect(jsonDecode(merged), {
      'researchLog': 'kept',
      'providerFailover': notice.toJson(),
    });
    expect(notice.mergeInto('[1]'), isNull);
    expect(() => notice.mergeInto('{'), throwsFormatException);
  });

  test('ignores malformed notices', () {
    expect(ProviderFailoverNotice.fromMetadata(null), isNull);
    expect(
      ProviderFailoverNotice.fromMetadata({
        'providerFailover': {'from': 'google'},
      }),
      isNull,
    );
  });

  test('brand names identify the provider, not a generic label', () {
    expect(providerFailoverBrandName('google'), 'Google Gemini');
    expect(providerFailoverBrandName('openRouter'), 'OpenRouter');
  });
}

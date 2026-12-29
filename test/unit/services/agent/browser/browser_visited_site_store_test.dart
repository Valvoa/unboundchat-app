// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/agent/browser/browser_visited_site_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final recovery in ['remember', 'forget', 'forgetAll']) {
    test('$recovery runs in order after a failed queued lookup', () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final identity = LocalDataIdentity.authenticated('account-a');
      final otherIdentity = LocalDataIdentity.authenticated('account-b');
      final failedLookup = Completer<SharedPreferences>();
      var lookups = 0;
      final store = SharedPreferencesBrowserVisitedSiteStore(
        identity: identity,
        preferences: () {
          lookups++;
          return lookups == 2 ? failedLookup.future : Future.value(preferences);
        },
      );
      final other = SharedPreferencesBrowserVisitedSiteStore(
        identity: otherIdentity,
        preferences: () async => preferences,
      );
      await store.remember('old.example');
      await other.remember('other.example');
      final failure = StateError('synthetic storage failure');
      final failed = store.remember('failed.example');
      final observed = expectLater(failed, throwsA(same(failure)));
      final recovered = switch (recovery) {
        'remember' => store.remember('recovered.example'),
        'forget' => store.forget('old.example'),
        _ => store.forgetAll(),
      };
      final last = store.remember('last.example');
      await Future<void>.delayed(Duration.zero);
      expect(lookups, 2, reason: 'queued writes cannot overtake a lookup');
      failedLookup.completeError(failure);
      await observed;
      await recovered;
      await last;
      expect(await store.hosts(), [
        'last.example',
        if (recovery == 'remember') ...['recovered.example', 'old.example'],
      ]);
      expect(await other.hosts(), ['other.example']);
    });
  }

  test(
    'failure inside queued work also releases the serialization tail',
    () async {
      final identity = LocalDataIdentity.authenticated('account-a');
      final key = localDataPreferenceKey(
        identity,
        'agent_browser_visited_hosts_v1',
      );
      SharedPreferences.setMockInitialValues({key: 42});
      final preferences = await SharedPreferences.getInstance();
      final store = SharedPreferencesBrowserVisitedSiteStore(
        identity: identity,
        preferences: () async => preferences,
      );
      await expectLater(
        store.remember('failed.example'),
        throwsA(isA<TypeError>()),
      );
      await preferences.remove(key);
      await store.remember('recovered.example');
      expect(await store.hosts(), ['recovered.example']);
      await store.forgetAll();
      expect(await store.hosts(), isEmpty);
    },
  );
}

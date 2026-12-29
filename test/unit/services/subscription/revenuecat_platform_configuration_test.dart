// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';

final class _StoreKeyRevenueCatService extends RevenueCatService {
  _StoreKeyRevenueCatService(this._storeKey)
    : super(SupabaseClient('https://example.supabase.co', 'anon-key'));

  final String? _storeKey;

  @override
  String? get storeApiKey => _storeKey;
}

void main() {
  test('store API key selection matches purchases_flutter platforms', () {
    final android = RevenueCatService.storeApiKeyForPlatform(
      TargetPlatform.android,
    );
    final ios = RevenueCatService.storeApiKeyForPlatform(TargetPlatform.iOS);
    final macos = RevenueCatService.storeApiKeyForPlatform(
      TargetPlatform.macOS,
    );

    expect(android, startsWith('goog_'));
    expect(ios, startsWith('appl_'));
    expect(macos, ios);
    expect(
      RevenueCatService.storeApiKeyForPlatform(TargetPlatform.windows),
      isNull,
    );
    expect(
      RevenueCatService.storeApiKeyForPlatform(TargetPlatform.linux),
      isNull,
    );
  });

  test(
    'blocked initialization distinguishes unavailable SDK from key',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final unavailable = _StoreKeyRevenueCatService(null);
      addTearDown(unavailable.dispose);
      await unavailable.initialize();

      final unavailableEvent = logLines.singleWhere(
        (line) => line.contains(
          'event=${LogEvents.subscriptionRevenueCatInitializeBlocked.id}',
        ),
      );
      expect(unavailableEvent, contains('reason=store_sdk_unavailable'));
      expect(unavailableEvent, isNot(contains('reason=api_key_missing')));
      expect(unavailable.isSdkConfigured, isFalse);

      logLines.clear();
      final missingKey = _StoreKeyRevenueCatService('YOUR_TEST_STORE_KEY');
      addTearDown(missingKey.dispose);
      await missingKey.initialize();

      final missingKeyEvent = logLines.singleWhere(
        (line) => line.contains(
          'event=${LogEvents.subscriptionRevenueCatInitializeBlocked.id}',
        ),
      );
      expect(missingKeyEvent, contains('reason=api_key_missing'));
      expect(missingKeyEvent, isNot(contains('reason=store_sdk_unavailable')));
      expect(missingKey.isSdkConfigured, isFalse);
    },
  );
}

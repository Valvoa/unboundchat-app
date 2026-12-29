// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/catalog_key_rejection_fixtures.dart';
import '../../../helpers/deployment_fixtures.dart';

final _online = StateProvider<bool>((_) => true);

/// A catalog container with the real notifier, real provider services and a
/// switchable connection.
ProviderContainer _catalog(
  CatalogTransport transport, {
  Set<ApiProvider> keys = const {},
  bool freeTier = false,
}) {
  final setup = keyRejectedOverrides(
    transport: transport,
    keys: keys,
    freeTier: freeTier,
  );
  addTearDown(setup.db.close);
  final container = ProviderContainer(
    retry: (_, _) => null,
    overrides: [
      ...setup.overrides.where(
        (override) => override.origin != isOnlineProvider,
      ),
      isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
    ],
  );
  addTearDown(container.dispose);
  container.listen(modelsNotifierProvider, (_, _) {});
  return container;
}

/// Advances the fake clock in small steps so each retry load can settle.
Future<void> _elapse(WidgetTester tester, Duration total) async {
  const step = Duration(seconds: 1);
  for (var waited = Duration.zero; waited < total; waited += step) {
    await tester.pump(step);
  }
}

const _load = settleCatalogLoad;

/// Catalog loads that reached the provider; OpenRouter asks twice per load
/// (models and ZDR list), the other providers once.
int _loads(CatalogTransport transport, CatalogRoute route) {
  final count = transport.requests[route] ?? 0;
  return route == CatalogRoute.openRouter ? count ~/ 2 : count;
}

void main() {
  setUp(() {
    AppConfig.debugApplePureByokOverride = false;
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    BackendBuildProfile.debugSelectedOverride = null;
  });

  testWidgets('an own-key 401 pauses automatic retries until something '
      'changes', (tester) async {
    final transport = CatalogTransport((_) => keyRejected401);
    final container = _catalog(transport, keys: {ApiProvider.openRouter});
    final notifier = container.read(modelsNotifierProvider.notifier);

    await _load(tester, notifier.fetchModels());
    expect(_loads(transport, CatalogRoute.openRouter), 1);
    await _elapse(tester, const Duration(minutes: 10));
    expect(
      _loads(transport, CatalogRoute.openRouter),
      1,
      reason: 'a rejected key cannot recover on a timer',
    );

    container.read(_online.notifier).state = false;
    await tester.pump();
    container.read(_online.notifier).state = true;
    await _elapse(tester, const Duration(seconds: 10));
    expect(
      _loads(transport, CatalogRoute.openRouter),
      1,
      reason: 'reconnecting does not make a rejected key valid',
    );

    // Retry, pull-to-refresh and the top-bar refresh all force one load.
    await _load(tester, notifier.fetchModels(forceRefresh: true));
    expect(_loads(transport, CatalogRoute.openRouter), 2);
    await _elapse(tester, const Duration(minutes: 10));
    expect(_loads(transport, CatalogRoute.openRouter), 2);

    // Saving, deleting or syncing a key rebuilds the catalog notifier.
    container.invalidate(modelsNotifierProvider);
    await _load(
      tester,
      container.read(modelsNotifierProvider.notifier).fetchModels(),
    );
    expect(_loads(transport, CatalogRoute.openRouter), 3);
    await _elapse(tester, const Duration(minutes: 10));
    expect(_loads(transport, CatalogRoute.openRouter), 3);
    container.dispose();
  });

  for (final control in [
    (name: 'a network failure', reply: null as CatalogReply, freeTier: false),
    (name: 'an HTML 403 block page', reply: htmlBlockPage403, freeTier: false),
    (name: 'a free-service 401', reply: keyRejected401, freeTier: true),
  ]) {
    testWidgets('${control.name} still retries after 5 seconds', (
      tester,
    ) async {
      final transport = CatalogTransport((_) => control.reply);
      final container = _catalog(
        transport,
        keys: control.freeTier ? const {} : {ApiProvider.openRouter},
        freeTier: control.freeTier,
      );
      final route = control.freeTier
          ? CatalogRoute.freeTier
          : CatalogRoute.openRouter;

      await _load(
        tester,
        container.read(modelsNotifierProvider.notifier).fetchModels(),
      );
      final first = transport.requests[route] ?? 0;
      expect(first, greaterThan(0));
      await _elapse(tester, const Duration(seconds: 6));
      expect(transport.requests[route] ?? 0, greaterThan(first));
      // Disposal cancels the next retry before the pending-timer check.
      container.dispose();
    });
  }

  testWidgets('an own-key 401 beside a network failure keeps retrying', (
    tester,
  ) async {
    final transport = CatalogTransport(
      (route) => route == CatalogRoute.openAi ? null : keyRejected401,
    );
    final container = _catalog(
      transport,
      keys: {ApiProvider.openRouter, ApiProvider.openAi},
    );

    await _load(
      tester,
      container.read(modelsNotifierProvider.notifier).fetchModels(),
    );
    expect(_loads(transport, CatalogRoute.openRouter), 1);
    await _elapse(tester, const Duration(seconds: 6));
    expect(_loads(transport, CatalogRoute.openRouter), 2);
    container.dispose();
  });
}

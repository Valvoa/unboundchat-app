// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/stats_provider.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

class _Service extends Mock implements OpenRouterService {}

void main() {
  test('null balance means absent configuration', () async {
    final container = ProviderContainer(
      overrides: [
        asyncOpenRouterServiceProvider.overrideWith((_) async => null),
      ],
    );
    addTearDown(container.dispose);
    expect(await container.read(openRouterBalanceProvider.future), isNull);
  });
  test('free tier has no configured balance key', () async {
    final service = _Service();
    when(() => service.isFreeTier).thenReturn(true);
    final container = ProviderContainer(
      overrides: [
        asyncOpenRouterServiceProvider.overrideWith((_) async => service),
      ],
    );
    addTearDown(container.dispose);
    expect(await container.read(openRouterBalanceProvider.future), isNull);
    verifyNever(service.getBalance);
  });
  for (final code in [
    ApiErrorCode.networkError,
    ApiErrorCode.authError,
    ApiErrorCode.timeout,
  ]) {
    test(
      'configured balance failure preserves classification $code and refresh',
      () async {
        final service = _Service();
        when(() => service.isFreeTier).thenReturn(false);
        final failure = OpenRouterException(
          'private-failure-content',
          code: code,
        );
        when(service.getBalance).thenThrow(failure);
        final container = ProviderContainer(
          overrides: [
            asyncOpenRouterServiceProvider.overrideWith((_) async => service),
          ],
        );
        addTearDown(container.dispose);
        await expectLater(
          container.read(openRouterBalanceProvider.future),
          throwsA(same(failure)),
        );
        expect(container.read(openRouterBalanceProvider).hasError, isTrue);
        const balance = OpenRouterBalance(
          usage: 1,
          usageDaily: 0,
          usageWeekly: 0,
          usageMonthly: 0,
          isFreeTier: false,
        );
        when(service.getBalance).thenAnswer((_) async => balance);
        container.invalidate(openRouterBalanceProvider);
        expect(
          await container.read(openRouterBalanceProvider.future),
          same(balance),
        );
      },
    );
  }
}

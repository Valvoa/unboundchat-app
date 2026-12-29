// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test(
    'disposing an unresolved catalog logs cancellation without ERROR',
    () async {
      final logs = <String>[];
      final observed = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('boundedEvent=model_engine_catalog_load_timed_out') &&
            !observed.isCompleted) {
          observed.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      final listening = Completer<void>();
      final source = StreamController<ChatEngineCatalog>(
        onListen: listening.complete,
      );
      addTearDown(source.close);
      final container = ProviderContainer(
        overrides: [
          chatEngineCatalogProvider.overrideWith((ref) => source.stream),
        ],
      );
      container.listen(boundedChatEngineCatalogProvider, (_, _) {});
      await listening.future;
      container.dispose();
      await observed.future;
      final bounded = logs.where(
        (line) =>
            line.contains('boundedEvent=model_engine_catalog_load_timed_out'),
      );
      expect(bounded, hasLength(1));
      expect(bounded.single, contains('WARNING'));
      expect(
        bounded.single,
        contains('event=performance.bounded_operation.cancelled'),
      );
      expect(bounded.single, contains('errorCode=async_operation_cancelled'));
      expect(bounded.single, contains('reason=engine_catalog_disposed'));
      expect(logs.where((line) => line.contains('ERROR')), isEmpty);
    },
  );

  test('an active catalog failure retains ERROR severity', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final source = StreamController<ChatEngineCatalog>();
    addTearDown(source.close);
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        chatEngineCatalogProvider.overrideWith((ref) => source.stream),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      boundedChatEngineCatalogProvider,
      (_, _) {},
    );
    addTearDown(subscription.close);
    final result = expectLater(
      container.read(boundedChatEngineCatalogProvider.future),
      throwsA(isA<StateError>()),
    );
    source.addError(StateError('private-catalog-canary'));
    await result;
    final failed = logs.where(
      (line) => line.contains('event=performance.bounded_operation.failed'),
    );
    expect(failed, hasLength(1));
    expect(failed.single, contains('ERROR'));
    expect(failed.single, contains('errorCode=operation_invalid_state'));
    expect(logs.join(), isNot(contains('private-catalog-canary')));
  });
}

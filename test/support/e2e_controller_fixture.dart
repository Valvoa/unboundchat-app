// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

/// Runs a controller through its real Riverpod build/disposal lifecycle.
final class E2eControllerFixture<N extends Notifier<S>, S> {
  E2eControllerFixture(
    N Function() create, {
    NotifierProvider<N, S>? provider,
    List<Override> overrides = const [],
  }) {
    this.provider = provider ?? NotifierProvider<N, S>(create);
    container = ProviderContainer.test(
      overrides: [
        if (provider != null) provider.overrideWith(create),
        ...overrides,
      ],
    );
    notifier = container.read(this.provider.notifier);
  }

  late final NotifierProvider<N, S> provider;
  late final ProviderContainer container;
  late final N notifier;

  ProviderSubscription<S> listen(void Function(S? previous, S next) listener) =>
      container.listen(provider, listener);

  Widget scope(Widget child) {
    // Shared app helpers wrap an empty scope; keep containerOf pointed at the
    // fixture that owns its overrides, including authority changes in tests.
    final content = child is ProviderScope && child.overrides.isEmpty
        ? child.child
        : child;
    return UncontrolledProviderScope(container: container, child: content);
  }
}

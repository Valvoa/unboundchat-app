// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'turn_types.dart';

abstract interface class RuntimeRunContextRegistry {
  void bind(int runId, RuntimeTurnScope scope);
  RuntimeTurnScope? lookup(int runId);
  void unbind(int runId);
}

/// Keeps active run scopes available to tools until their turns end.
class InMemoryRuntimeRunContextRegistry implements RuntimeRunContextRegistry {
  final Map<int, RuntimeTurnScope> _scopes = {};
  @override
  void bind(int runId, RuntimeTurnScope scope) => _scopes[runId] = scope;
  @override
  RuntimeTurnScope? lookup(int runId) => _scopes[runId];
  @override
  void unbind(int runId) => _scopes.remove(runId);
}

final runtimeRunContextRegistryProvider = Provider<RuntimeRunContextRegistry>(
  (ref) => InMemoryRuntimeRunContextRegistry(),
);

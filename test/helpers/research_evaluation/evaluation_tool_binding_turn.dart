// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';

final Object _turnBindingKey = Object();

/// Actual native request retained by the transparent evaluation loop wrapper.
TurnRequest? get evaluationToolBindingTurn =>
    Zone.current[_turnBindingKey] as TurnRequest?;

/// Adds trusted session provenance while delegating the exact native lifecycle.
class EvaluationToolBindingTurnLoop implements TurnLoop {
  const EvaluationToolBindingTurnLoop(this.delegate);
  final TurnLoop delegate;
  @override
  TurnHandle start(TurnRequest request) => runZoned(
    () => delegate.start(request),
    zoneValues: {_turnBindingKey: request},
  );
}

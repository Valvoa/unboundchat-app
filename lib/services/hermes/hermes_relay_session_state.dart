// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

final class _AccountDeletingObservation {
  const _AccountDeletingObservation({
    required this.localDeviceId,
    required this.gatewayIds,
    required this.states,
  });

  final String? localDeviceId;
  final List<String> gatewayIds;
  final List<GatewaySession> states;
}

const _sessionFailureEvent = hermesSessionFailureEvent;
const _sessionFailureFields = hermesSessionFailureFields;
const _bestEffort = observeHermesSessionWork;
const _bestEffortFuture = observeHermesSessionFuture;

bool _isUuid(String value) => RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  caseSensitive: false,
).hasMatch(value);

// SPDX-License-Identifier: MIT
part of 'hermes_relay_client.dart';

/// Atomic first-chat bootstrap, kept optional for older transport adapters.
abstract interface class HermesRelayRootBootstrapTransport {
  Future<HermesRelayManagementChannel> ensureUsableRoot(String gatewayId);
}

/// Control-plane calls kept separate from messenger delivery fakes.
abstract interface class HermesRelayManagementTransport {
  Future<List<HermesRelayManagementGateway>> listManagementGateways();

  Future<List<HermesRelayManagementChannel>> listManagementChannels(
    String gatewayId,
  );

  Future<HermesRelayEnrollmentCode> issueEnrollmentCode();

  Future<HermesRelayManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  });

  Future<HermesRelayManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  });

  Future<HermesRelayManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  });

  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  });

  Future<void> revokeGateway(String gatewayId);
}

/// A relay gateway list that knows whether every entry parsed.
///
/// An incomplete list cannot prove that an agent it does not name is gone.
final class HermesRelayListing<T> extends UnmodifiableListView<T> {
  HermesRelayListing(super.source, {required this.complete});

  final bool complete;
}

/// Whether [list] named every gateway the relay sent; a plain list counts as
/// complete.
bool hermesRelayListIsComplete(List<Object?> list) =>
    list is! HermesRelayListing || list.complete;

/// The rows of a gateway list reply and whether the relay sent all of them.
///
/// A relay that left gateways out says so with a top-level `complete: false`.
/// Older relays omit the field, which keeps the list complete.
(List<Object?>, bool) _gatewayListReply(Object? response) {
  final json = _object(response);
  final complete = json.containsKey('complete')
      ? json.remove('complete')
      : true;
  _exactKeys(json, const {'gateways'});
  if (complete is! bool) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  return (_list(json['gateways']), complete);
}

/// A valid management reply received after this client lost local ownership.
///
/// [response] is parsed and checked for the requested remote operation.
/// It stays in RAM and is deliberately omitted from [toString].
final class HermesRelayManagementResponseWithoutIdentity implements Exception {
  const HermesRelayManagementResponseWithoutIdentity(this.response);

  final Object? response;

  @override
  String toString() => 'HermesRelayManagementResponseWithoutIdentity';
}

/// Current remote status for one account-owned gateway.
final class HermesRelayManagementGateway {
  const HermesRelayManagementGateway({
    required this.gatewayId,
    required this.connected,
    required this.createdAt,
  });

  factory HermesRelayManagementGateway.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {
      'gatewayId',
      'state',
      'connected',
      'createdAt',
      'channelCount',
      'deviceCount',
      'queuedMessageCount',
      'undeliveredEventCount',
      'undeliveredBytes',
    });
    if (json['state'] != 'active' || json['connected'] is! bool) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    for (final key in const [
      'channelCount',
      'deviceCount',
      'queuedMessageCount',
      'undeliveredEventCount',
      'undeliveredBytes',
    ]) {
      _nonNegativeSafeInt(json[key]);
    }
    return HermesRelayManagementGateway(
      gatewayId: _id(json['gatewayId']),
      connected: json['connected'] as bool,
      createdAt: _managementEpochMilliseconds(json['createdAt']),
    );
  }

  final String gatewayId;
  final bool connected;
  final DateTime createdAt;
}

/// [gateways] with the `connected` flag of every entry a session pass [named]
/// taken from that pass's [connected] ids, or null when no flag changes. No
/// entry is added or dropped.
List<HermesRelayManagementGateway>? hermesGatewaysWithSessionFlags(
  List<HermesRelayManagementGateway> gateways,
  Set<String> named,
  Set<String> connected,
) {
  bool stale(HermesRelayManagementGateway gateway) =>
      named.contains(gateway.gatewayId) &&
      gateway.connected != connected.contains(gateway.gatewayId);
  if (!gateways.any(stale)) return null;
  return List.unmodifiable([
    for (final gateway in gateways)
      stale(gateway)
          ? HermesRelayManagementGateway(
              gatewayId: gateway.gatewayId,
              connected: !gateway.connected,
              createdAt: gateway.createdAt,
            )
          : gateway,
  ]);
}

/// Current remote metadata for one channel.
final class HermesRelayManagementChannel {
  const HermesRelayManagementChannel({
    required this.gatewayId,
    required this.channelId,
    required this.displayName,
    required this.archived,
    required this.home,
    required this.createdAt,
  });

  factory HermesRelayManagementChannel.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {
      'gatewayId',
      'channelId',
      'displayName',
      'archived',
      'home',
      'createdAt',
    });
    if (json['archived'] is! bool || json['home'] is! bool) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesRelayManagementChannel(
      gatewayId: _id(json['gatewayId']),
      channelId: _id(json['channelId']),
      displayName: _managementDisplayName(json['displayName']),
      archived: json['archived'] as bool,
      home: json['home'] as bool,
      createdAt: _managementEpochMilliseconds(json['createdAt']),
    );
  }

  final String gatewayId;
  final String channelId;
  final String displayName;
  final bool archived;
  final bool home;
  final DateTime createdAt;
}

/// Opaque, short-lived enrollment credential held only in RAM by the caller.
final class HermesRelayEnrollmentCode {
  const HermesRelayEnrollmentCode({
    required this.code,
    required this.expiresAt,
  });

  factory HermesRelayEnrollmentCode.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {'enrollmentToken', 'expiresAt'});
    final code = json['enrollmentToken'];
    if (code is! String || code.isEmpty || code.length > 4096) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidContent,
      );
    }
    final expiresAtSeconds = _nonNegativeSafeInt(json['expiresAt']);
    if (expiresAtSeconds > 8640000000000) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    return HermesRelayEnrollmentCode(
      code: code,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        expiresAtSeconds * 1000,
        isUtc: true,
      ),
    );
  }

  final String code;
  final DateTime expiresAt;
}

mixin _HermesRelayManagementClientMixin
    implements
        HermesRelayManagementTransport,
        HermesRelayRootBootstrapTransport {
  Future<T> _managementRequest<T>(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    required T Function(Object? response) validateResponse,
  });

  Uri _managementUri(List<String> suffix);

  @override
  Future<List<HermesRelayManagementGateway>> listManagementGateways() async {
    return _managementRequest(
      'GET',
      _managementUri(const ['v1', 'relay', 'gateways']),
      validateResponse: (response) {
        final (rows, relayComplete) = _gatewayListReply(response);
        final gateways = <HermesRelayManagementGateway>[];
        var complete = relayComplete;
        for (final value in rows) {
          try {
            gateways.add(HermesRelayManagementGateway.fromJson(_object(value)));
            // log-hygiene: ignore _reportGatewayReadFailure emits the typed gateway diagnostic.
          } on HermesRelayWireException catch (error) {
            // A deleted gateway is gone, not unreadable: the list stays full.
            if (value is! Map || value['state'] != 'deleted') complete = false;
            _reportGatewayReadFailure(
              error,
              stage: 'gateway',
              gatewayId: value is Map && value['gatewayId'] is String
                  ? value['gatewayId'] as String
                  : null,
            );
          }
        }
        return HermesRelayListing(gateways, complete: complete);
      },
    );
  }

  @override
  Future<List<HermesRelayManagementChannel>> listManagementChannels(
    String gatewayId,
  ) async {
    return _managementRequest(
      'GET',
      _managementUri(['v1', 'relay', 'gateways', _id(gatewayId), 'channels']),
      validateResponse: (response) {
        final json = _object(response, const {'channels'});
        final channels = _list(json['channels'])
            .map(
              (value) => HermesRelayManagementChannel.fromJson(_object(value)),
            )
            .toList(growable: false);
        if (channels.any((channel) => channel.gatewayId != gatewayId)) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidId,
          );
        }
        return List<HermesRelayManagementChannel>.unmodifiable(channels);
      },
    );
  }

  @override
  Future<HermesRelayManagementChannel> ensureUsableRoot(String gatewayId) =>
      _managementRequest(
        'POST',
        _managementUri(['v1', 'relay', 'gateways', _id(gatewayId), 'channels']),
        data: {'ensureUsableRoot': true},
        validateResponse: (response) {
          final channel = HermesRelayManagementChannel.fromJson(
            _object(response),
          );
          _requireManagementChannelOwner(channel, gatewayId);
          if (channel.archived) {
            throw const HermesRelayWireException(
              HermesRelayWireFailure.invalidShape,
            );
          }
          return channel;
        },
      );

  @override
  Future<HermesRelayEnrollmentCode> issueEnrollmentCode() => _managementRequest(
    'POST',
    _managementUri(const ['v1', 'relay', 'enrollment-tokens']),
    validateResponse: (response) =>
        HermesRelayEnrollmentCode.fromJson(_object(response)),
  );

  @override
  Future<HermesRelayManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) async {
    final normalizedName = _managementDisplayName(displayName);
    return _managementRequest(
      'POST',
      _managementUri(['v1', 'relay', 'gateways', _id(gatewayId), 'channels']),
      data: {'displayName': normalizedName},
      validateResponse: (response) {
        final channel = HermesRelayManagementChannel.fromJson(
          _object(response),
        );
        _requireManagementChannelOwner(channel, gatewayId);
        if (channel.displayName != normalizedName) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidShape,
          );
        }
        return channel;
      },
    );
  }

  @override
  Future<HermesRelayManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    final normalizedName = _managementDisplayName(displayName);
    return _patchManagementChannel(
      gatewayId: gatewayId,
      channelId: channelId,
      data: {'displayName': normalizedName},
      expectedDisplayName: normalizedName,
    );
  }

  @override
  Future<HermesRelayManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    return _patchManagementChannel(
      gatewayId: gatewayId,
      channelId: channelId,
      data: {'archived': archived},
      expectedArchived: archived,
    );
  }

  Future<HermesRelayManagementChannel> _patchManagementChannel({
    required String gatewayId,
    required String channelId,
    required Map<String, Object?> data,
    String? expectedDisplayName,
    bool? expectedArchived,
  }) async {
    return _managementRequest(
      'PATCH',
      _managementUri([
        'v1',
        'relay',
        'gateways',
        _id(gatewayId),
        'channels',
        _id(channelId),
      ]),
      data: data,
      validateResponse: (response) {
        final channel = HermesRelayManagementChannel.fromJson(
          _object(response),
        );
        _requireManagementChannelOwner(
          channel,
          gatewayId,
          channelId: channelId,
        );
        if ((expectedDisplayName != null &&
                channel.displayName != expectedDisplayName) ||
            (expectedArchived != null &&
                channel.archived != expectedArchived)) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidShape,
          );
        }
        return channel;
      },
    );
  }

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) async {
    await _managementRequest<Object?>(
      'DELETE',
      _managementUri([
        'v1',
        'relay',
        'gateways',
        _id(gatewayId),
        'channels',
        _id(channelId),
      ]),
      validateResponse: _validateEmptyManagementResponse,
    );
  }

  @override
  Future<void> revokeGateway(String gatewayId) async {
    await _managementRequest<Object?>(
      'DELETE',
      _managementUri(['v1', 'relay', 'gateways', _id(gatewayId)]),
      validateResponse: _validateEmptyManagementResponse,
    );
  }
}

Object? _validateEmptyManagementResponse(Object? response) {
  if (response != null && response != '') {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  return null;
}

void _requireManagementChannelOwner(
  HermesRelayManagementChannel channel,
  String gatewayId, {
  String? channelId,
}) {
  if (channel.gatewayId != gatewayId ||
      (channelId != null && channel.channelId != channelId)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
}

String _managementDisplayName(Object? value) {
  if (value is! String) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > 120) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidContent);
  }
  return trimmed;
}

DateTime _managementEpochMilliseconds(Object? value) {
  final milliseconds = _nonNegativeSafeInt(value);
  if (milliseconds > 8640000000000000) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
}

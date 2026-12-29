// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:crypto/crypto.dart' show Digest;

import '../sync/sync_identity_guard.dart';
import '../cloud/cloud_grant_headers.dart';
import 'hermes_relay_client.dart';
import 'hermes_transfer_admission.dart';

import '../../features/hermes/hermes_media.dart';
import '../../features/hermes/hermes_messenger.dart'
    show hermesMaximumIdCharacters;
import 'hermes_relay_protocol.dart';
import 'hermes_relay_protocol_v3.dart';
import 'hermes_relay_wire.dart';

/// The relay journal's closed action states; ready is not message acceptance.
enum HermesRelayMediaActionState {
  inProgress('in_progress'),
  outcomeUnknown('outcome_unknown'),
  cleanupPending('cleanup_pending'),
  retryable('retryable'),
  ready('ready'),
  cancelPending('cancel_pending'),
  cancelled('cancelled'),
  committed('committed');

  const HermesRelayMediaActionState(this.wireName);
  final String wireName;
}

/// Fresh relay authority for one exact device and capability revision.
///
/// This value grants neither local publication nor restored-transfer adoption.
final class HermesRelayMediaContext {
  HermesRelayMediaContext._({
    required this.gatewayId,
    required this.accountGeneration,
    required this.gatewayGeneration,
    required this.deviceId,
    required this.deviceGeneration,
    required this.capabilityRevision,
  });

  factory HermesRelayMediaContext.fromJson(Map<String, Object?> json) {
    _keys(json, const {
      'protocolVersion',
      'type',
      'gatewayId',
      'accountGeneration',
      'gatewayGeneration',
      'deviceId',
      'deviceGeneration',
      'capabilityRevision',
    });
    final revision = json['capabilityRevision'];
    if (json['protocolVersion'] is! int ||
        (json['protocolVersion'] != 2 && json['protocolVersion'] != 3) ||
        json['type'] != 'media_context' ||
        revision is! int ||
        revision < 0 ||
        revision > 9007199254740991) {
      _invalid();
    }
    return HermesRelayMediaContext._(
      gatewayId: _relayId(json['gatewayId']),
      accountGeneration: _uuid(json['accountGeneration']),
      gatewayGeneration: _uuid(json['gatewayGeneration']),
      deviceId: _uuid(json['deviceId']),
      deviceGeneration: _uuid(json['deviceGeneration']),
      capabilityRevision: revision,
    );
  }

  final String gatewayId;
  final String accountGeneration;
  final String gatewayGeneration;
  final String deviceId;
  final String deviceGeneration;
  final int capabilityRevision;

  bool matchesRequest({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
  }) =>
      this.gatewayId == gatewayId &&
      this.deviceId == deviceId &&
      this.deviceGeneration == deviceGeneration &&
      this.capabilityRevision == capabilityRevision;

  bool ownsUpload(HermesRelayMediaUploadIntent intent) =>
      accountGeneration == intent.accountGeneration &&
      gatewayGeneration == intent.gatewayGeneration &&
      deviceId == intent.deviceId &&
      deviceGeneration == intent.deviceGeneration;
}

/// Exact immutable upload identity echoed by the relay on reconciliation.
final class HermesRelayMediaUploadIntent {
  HermesRelayMediaUploadIntent._(this.json);

  factory HermesRelayMediaUploadIntent.fromJson(Map<String, Object?> json) {
    _keys(json, {
      'accountGeneration',
      'gatewayGeneration',
      'deviceId',
      'deviceGeneration',
      'channelId',
      if (json.containsKey('conversationId')) 'conversationId',
      'clientMessageId',
      'direction',
      'mediaKind',
      'mime',
      'filename',
      'size',
      'declaredSha256',
    });
    if (json.containsKey('conversationId')) {
      HermesRelayV3MediaUploadIntent.fromJson(json);
    }
    for (final key in const [
      'accountGeneration',
      'gatewayGeneration',
      'deviceId',
      'deviceGeneration',
      'channelId',
      'clientMessageId',
    ]) {
      _uuid(json[key]);
    }
    if (json['direction'] != 'app_to_hermes') _invalid();
    final kind = _kind(json['mediaKind']);
    final size = json['size'];
    if (size is! int || size < 1 || size > hermesMediaMaximumBytes) _invalid();
    final mime = _string(json['mime']);
    final filename = _string(json['filename']);
    final digest = _digest(json['declaredSha256']);
    // Shares the local vault's filename, MIME/kind and byte-limit contract.
    HermesMediaStoreIntent(
      version: HermesMediaAssetVersion(_uuid(json['clientMessageId']), 1),
      direction: HermesMessageDirection.outbound,
      kind: kind,
      mimeType: mime,
      displayName: filename,
      size: size,
      expectedSha256: digest,
    ).validate();
    return HermesRelayMediaUploadIntent._(Map.unmodifiable(json));
  }

  final Map<String, Object?> json;
  String get accountGeneration => json['accountGeneration']! as String;
  String get gatewayGeneration => json['gatewayGeneration']! as String;
  String get deviceId => json['deviceId']! as String;
  String get deviceGeneration => json['deviceGeneration']! as String;
  String get channelId => json['channelId']! as String;
  String? get conversationId => json['conversationId'] as String?;
  String get clientMessageId => json['clientMessageId']! as String;
  String get sha256 => json['declaredSha256']! as String;
  int get size => json['size']! as int;

  bool matches(HermesRelayMediaUploadIntent other) =>
      json.length == other.json.length &&
      json.keys.every((key) => json[key] == other.json[key]);

  Map<String, String> headers(String mediaActionId) => {
    'Content-Type': json['mime']! as String,
    'Content-Length': '$size',
    'X-Media-Filename-Utf8': base64Url
        .encode(utf8.encode(json['filename']! as String))
        .replaceAll('=', ''),
    'X-Media-Action-Id': _uuid(mediaActionId),
    'X-Hermes-Channel-Id': channelId,
    'X-Hermes-Conversation-Id': ?conversationId,
    'X-Client-Message-Id': clientMessageId,
    'X-Media-Kind': json['mediaKind']! as String,
    'X-Media-Sha256': sha256,
  };
}

/// The caption and optional reply target are frozen along with the action IDs.
final class HermesRelayMediaSendIntent {
  HermesRelayMediaSendIntent._(this.json);

  factory HermesRelayMediaSendIntent.fromJson(Map<String, Object?> json) {
    _keys(json, {
      'type',
      'channelId',
      if (json.containsKey('conversationId')) 'conversationId',
      'clientMessageId',
      'mediaActionId',
      'mediaId',
      'mediaKind',
      'caption',
      if (json.containsKey('replyToMessageId')) 'replyToMessageId',
    });
    if (json.containsKey('conversationId')) {
      HermesRelayV3SendMediaAction.fromJson(json);
    }
    if (json['type'] != 'send_media') _invalid();
    for (final key in const [
      'channelId',
      'clientMessageId',
      'mediaActionId',
      'mediaId',
    ]) {
      _uuid(json[key]);
    }
    if (json.containsKey('replyToMessageId')) {
      _relayId(json['replyToMessageId']);
    }
    _kind(json['mediaKind']);
    final caption = _string(json['caption']);
    if (caption.length > 4096 || utf8.decode(utf8.encode(caption)) != caption) {
      _invalid();
    }
    return HermesRelayMediaSendIntent._(Map.unmodifiable(json));
  }

  final Map<String, Object?> json;

  bool matches(HermesRelayMediaSendIntent other) =>
      json.length == other.json.length &&
      json.keys.every((key) => json[key] == other.json[key]);
}

/// Validated journal evidence, still requiring comparison with the local owner.
final class HermesRelayMediaActionStatus {
  HermesRelayMediaActionStatus._({
    required this.gatewayId,
    required this.mediaActionId,
    required this.mediaId,
    required this.state,
    required this.uploadIntent,
    required this.sendIntent,
    required this.verifiedSha256,
    required this.acceptedResult,
  });

  factory HermesRelayMediaActionStatus.fromJson(Map<String, Object?> json) {
    _keys(json, const {
      'protocolVersion',
      'type',
      'gatewayId',
      'mediaActionId',
      'mediaId',
      'state',
      'uploadIntent',
      'sendIntent',
      'verifiedSha256',
      'acceptedResult',
    });
    if (json['protocolVersion'] is! int ||
        (json['protocolVersion'] != 2 && json['protocolVersion'] != 3) ||
        json['type'] != 'media_action_status') {
      _invalid();
    }
    final gateway = _relayId(json['gatewayId']);
    final action = _uuid(json['mediaActionId']);
    final state = HermesRelayMediaActionState.values
        .where((value) => value.wireName == json['state'])
        .firstOrNull;
    if (state == null) _invalid();
    final media = json['mediaId'] == null ? null : _uuid(json['mediaId']);
    final upload = json['uploadIntent'] == null
        ? null
        : HermesRelayMediaUploadIntent.fromJson(_object(json['uploadIntent']));
    final send = json['sendIntent'] == null
        ? null
        : HermesRelayMediaSendIntent.fromJson(_object(json['sendIntent']));
    final verified = json['verifiedSha256'] == null
        ? null
        : _digest(json['verifiedSha256']);
    final accepted = json['acceptedResult'] == null
        ? null
        : HermesRelayMessageAccepted.fromJson(_object(json['acceptedResult']));
    if ((media == null) != (upload == null)) _invalid();
    if (upload == null) {
      if (state != HermesRelayMediaActionState.cancelled ||
          send != null ||
          verified != null ||
          accepted != null) {
        _invalid();
      }
    } else {
      if (verified != null && verified != upload.sha256) _invalid();
      switch (state) {
        case HermesRelayMediaActionState.committed:
          if (send == null ||
              accepted == null ||
              verified == null ||
              send.json['mediaActionId'] != action ||
              send.json['mediaId'] != media ||
              send.json['channelId'] != upload.channelId ||
              send.json['conversationId'] != upload.conversationId ||
              send.json['clientMessageId'] != upload.clientMessageId ||
              send.json['mediaKind'] != upload.json['mediaKind'] ||
              accepted.gatewayId != gateway ||
              accepted.channelId != upload.channelId ||
              accepted.conversationId != upload.conversationId ||
              accepted.messageId != upload.clientMessageId) {
            _invalid();
          }
        case HermesRelayMediaActionState.ready:
          if (verified == null || send != null || accepted != null) _invalid();
        case HermesRelayMediaActionState.cancelPending:
        case HermesRelayMediaActionState.cancelled:
          if (send != null || accepted != null) _invalid();
        case HermesRelayMediaActionState.inProgress:
        case HermesRelayMediaActionState.outcomeUnknown:
        case HermesRelayMediaActionState.cleanupPending:
        case HermesRelayMediaActionState.retryable:
          if (send != null || accepted != null || verified != null) _invalid();
      }
    }
    return HermesRelayMediaActionStatus._(
      gatewayId: gateway,
      mediaActionId: action,
      mediaId: media,
      state: state,
      uploadIntent: upload,
      sendIntent: send,
      verifiedSha256: verified,
      acceptedResult: accepted,
    );
  }

  final String gatewayId;
  final String mediaActionId;
  final String? mediaId;
  final HermesRelayMediaActionState state;
  final HermesRelayMediaUploadIntent? uploadIntent;
  final HermesRelayMediaSendIntent? sendIntent;
  final String? verifiedSha256;
  final HermesRelayMessageAccepted? acceptedResult;

  /// A tombstone alone cannot prove the ownership of an earlier upload.
  bool matchesUpload({
    required String gatewayId,
    required String mediaActionId,
    required HermesRelayMediaUploadIntent intent,
  }) =>
      this.gatewayId == gatewayId &&
      this.mediaActionId == mediaActionId &&
      uploadIntent?.matches(intent) == true;
}

Never _invalid() =>
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
void _keys(Map<String, Object?> json, Set<String> keys) {
  if (json.length != keys.length || !keys.every(json.containsKey)) _invalid();
}

String _string(Object? value) {
  if (value is! String) _invalid();
  return value;
}

String _uuid(Object? value) {
  final text = _string(value);
  if (!RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  ).hasMatch(text)) {
    _invalid();
  }
  return text;
}

// Gateway and stock message IDs follow the existing relay ID contract. Only
// generation, action and file identities require UUIDs.
String _relayId(Object? value) {
  final text = _string(value);
  if (text.isEmpty || text.runes.length > hermesMaximumIdCharacters) _invalid();
  return text;
}

String _digest(Object? value) {
  final text = _string(value);
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(text)) _invalid();
  return text;
}

HermesMediaKind _kind(Object? value) {
  final kind = HermesMediaKind.values
      .where((kind) => kind.name == value)
      .firstOrNull;
  if (kind == null) _invalid();
  return kind;
}

Map<String, Object?> _object(Object? value) {
  if (value is! Map<String, Object?>) _invalid();
  return value;
}

/// An existing relay client exposes media with the same auth and HTTP owner.
abstract interface class HermesRelayMediaTransportOwner {
  HermesRelayMediaTransport get media;
}

/// Explicit media requests always carry a negotiated, generation-bound profile.
final class HermesRelayMediaRequest {
  const HermesRelayMediaRequest({
    required this.gatewayId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.protocol,
    this.channelId,
    this.conversationId,
  });
  final String? channelId;
  final String? conversationId;
  HermesRelayMediaRequest forConversation(String root, String conversation) =>
      HermesRelayMediaRequest(
        gatewayId: gatewayId,
        deviceId: deviceId,
        deviceGeneration: deviceGeneration,
        capabilityRevision: capabilityRevision,
        protocol: protocol,
        channelId: root,
        conversationId: conversation,
      );
  final String gatewayId;
  final String deviceId;
  final String deviceGeneration;
  final int capabilityRevision;
  final HermesRelayProtocolDescriptor protocol;

  Map<String, String> query() {
    _relayId(gatewayId);
    _uuid(deviceId);
    _uuid(deviceGeneration);
    if (capabilityRevision < 1 ||
        capabilityRevision > 9007199254740991 ||
        protocol.protocolVersion < 2 ||
        !protocol.supports(HermesRelayProtocolCapability.privateMedia)) {
      _invalid();
    }
    return {
      'protocolVersion': '${protocol.protocolVersion}',
      'accept': HermesRelayProtocolCapability.values
          .where(protocol.supports)
          .map((c) => c.wireName)
          .join(','),
      'deviceId': deviceId,
      'deviceGeneration': deviceGeneration,
      'capabilityRevision': '$capabilityRevision',
    };
  }
}

/// Control calls and bounded streams share the ordinary relay client lifetime.
/// Local raw HTTP response settlement, independent of AI transfer authority.
abstract interface class HermesRelayMediaResponseSettlement {
  Future<void> joinIncomingResponses({String? gatewayId});
}

abstract interface class HermesRelayMediaTransport {
  Future<void> acknowledge(
    HermesRelayMediaRequest request, {
    required int throughCursor,
    required List<HermesMediaAcknowledgement> dispositions,
  });

  void requestStop({String? gatewayId});
  Future<HermesRelayMediaContext> context(HermesRelayMediaRequest request);
  Future<HermesRelayMediaActionStatus> status(
    HermesRelayMediaRequest request,
    String actionId,
  );
  Future<bool> cancel(HermesRelayMediaRequest request, String actionId);
  Future<HermesRelayMessageAccepted> send(
    HermesRelayMediaRequest request,
    HermesRelayMediaSendIntent intent, {
    Future<void> Function()? beforeDispatch,
  });
  Future<HermesRelayMediaActionStatus> upload(
    HermesRelayMediaRequest request, {
    required String actionId,
    required HermesRelayMediaUploadIntent intent,
    required HermesMediaReadLease source,
    Future<void> Function()? beforeDispatch,
  });
  Future<void> download(
    HermesRelayMediaRequest request, {
    required String mediaId,
    required String eventId,
    CancelToken? cancelToken,
    required Future<void> Function(Stream<List<int>> bytes) consume,
  });
}

/// Uses the already-owned Dio/auth seams. It does not create a second client.
final class HermesRelayMediaHttp
    implements HermesRelayMediaTransport, HermesRelayMediaResponseSettlement {
  HermesRelayMediaHttp({
    required Dio dio,
    required Future<String> Function() bearer,
    required void Function() verifyIdentity,
    required Uri Function(List<String>, {Map<String, String>? query}) uri,
    Future<void> Function(String)? requireLegacy,
    CloudGrantTokenSource? serviceGrant,
    FutureOr<bool> Function()? chatNamingEnabled,
  }) : _dio = dio,
       _requireLegacy = requireLegacy,
       _serviceGrant = serviceGrant,
       _chatNamingEnabled = chatNamingEnabled,
       _bearer = bearer,
       _verifyIdentity = verifyIdentity,
       _uri = uri;
  final Dio _dio;
  final Future<void> Function(String)? _requireLegacy;
  final CloudGrantTokenSource? _serviceGrant;
  final FutureOr<bool> Function()? _chatNamingEnabled;
  final Future<String> Function() _bearer;
  final void Function() _verifyIdentity;
  final Uri Function(List<String>, {Map<String, String>? query}) _uri;

  final Map<CancelToken, Timer> _activeRequests = {};
  final Map<CancelToken, String> _requestGateways = {};
  final Map<CancelToken, Map<String, Object?>> _incomingResponseOwners = {};
  @override
  void requestStop({String? gatewayId}) {
    for (final token in _activeRequests.keys.toList()) {
      if (gatewayId != null && _requestGateways[token] != gatewayId) continue;
      token.cancel('media owner stopped');
    }
  }

  @override
  Future<void> joinIncomingResponses({String? gatewayId}) async {
    final owners = _incomingResponseOwners.entries
        .where(
          (entry) =>
              gatewayId == null || _requestGateways[entry.key] == gatewayId,
        )
        .toList(growable: false);
    if (gatewayId == null) {
      // Whole-service shutdown retains its original stop semantics.
      requestStop();
    } else {
      // A recipient retry owns only incoming responses in this snapshot.
      // Outgoing uploads and control requests on the same gateway continue.
      for (final entry in owners) {
        entry.key.cancel('incoming media owner stopped');
      }
    }
    await Future.wait(
      owners.map((entry) => closeHermesIncomingMediaResponse(entry.value)),
    );
  }

  Uri _endpoint(
    HermesRelayMediaRequest request,
    List<String> suffix, {
    Map<String, String> extra = const {},
  }) => _uri(
    ['v1', 'relay', 'gateways', request.gatewayId, ...suffix],
    query: {...request.query(), ...extra},
  );

  Future<Response<ResponseBody>> _open(
    String method,
    Uri uri,
    CancelToken cancel, {
    Object? data,
    Map<String, String> headers = const {},
    Future<void> Function()? beforeDispatch,
    Map<String, Object?>? dispatchIntent,
  }) async {
    final gatewayIndex = uri.pathSegments.indexOf('gateways');
    if (gatewayIndex >= 0 && gatewayIndex + 1 < uri.pathSegments.length) {
      await _requireLegacy?.call(uri.pathSegments[gatewayIndex + 1]);
      _requestGateways[cancel] = uri.pathSegments[gatewayIndex + 1];
    }
    _activeRequests[cancel] = Timer(const Duration(seconds: 60), () {
      cancel.cancel('media request deadline');
    });
    final token = await _bearer();
    final grantHeaders = await cloudGrantHeaders(_serviceGrant);
    await beforeDispatch?.call();
    _verifyIdentity();
    return _dio.requestUri<ResponseBody>(
      uri,
      data: data,
      cancelToken: cancel,
      options: Options(
        method: method,
        extra:
            dispatchIntent ??
            hermesTransferDispatchIntent(
              method,
              uri,
              data,
              cancelToken: cancel,
            ),
        headers: {
          'Authorization': 'Bearer $token',
          ...headers,
          ...grantHeaders,
        },
        responseType: ResponseType.stream,
        validateStatus: (status) => status != null,
        sendTimeout: const Duration(seconds: 60),
        receiveTimeout: const Duration(seconds: 60),
      ),
    );
  }

  Future<Object?> _json(Response<ResponseBody> response) async {
    final bytes = BytesBuilder(copy: false);
    final body = response.data;
    if (body == null) _invalid();
    await for (final chunk in body.stream) {
      if (bytes.length + chunk.length > 128 * 1024) _invalid();
      bytes.add(chunk);
    }
    final code = response.statusCode;
    if (code == null || code < 200 || code >= 300) {
      // Never retain or log an arbitrary remote error body.
      final errorBytes = bytes.takeBytes();
      throw HermesRelayMediaHttpFailure(
        code,
        code: _mediaRecoveryErrorCode(errorBytes),
        refusalReason: _mediaRefusalReason(errorBytes),
        retryAfter: parseHermesRelayTransportRetryAfter(
          response.headers.value('retry-after'),
          now: DateTime.now(),
        ),
      );
    }
    return bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes.takeBytes()));
  }

  Future<T> _control<T>(
    String method,
    Uri uri,
    T Function(Object?) parse, {
    Map<String, Object?>? data,
    Map<String, String> headers = const {},
    Future<void> Function()? beforeDispatch,
  }) async {
    final cancel = CancelToken();
    try {
      final response = await _open(
        method,
        uri,
        cancel,
        data: data,
        beforeDispatch: beforeDispatch,
        headers: {
          if (data != null) 'Content-Type': 'application/json',
          ...headers,
        },
      );
      final result = parse(await _json(response));
      try {
        _verifyIdentity();
      } on SyncOwnershipException {
        throw HermesRelayRichResponseWithoutIdentity<T>(result);
      }
      return result;
    } finally {
      cancel.cancel('media control settled');
      _activeRequests.remove(cancel)?.cancel();
      _requestGateways.remove(cancel);
    }
  }

  @override
  Future<void> acknowledge(
    HermesRelayMediaRequest request, {
    required int throughCursor,
    required List<HermesMediaAcknowledgement> dispositions,
  }) async {
    if (throughCursor < 1 ||
        throughCursor > 9007199254740991 ||
        dispositions.isEmpty ||
        dispositions.length > 100) {
      _invalid();
    }
    final expected = <String, HermesMediaAcknowledgement>{};
    for (final item in dispositions) {
      _uuid(item.mediaId);
      if (item.sequence > throughCursor ||
          item.sequence < 1 ||
          item.eventId.isEmpty ||
          item.eventId.length > 200 ||
          expected.containsKey(item.eventId)) {
        _invalid();
      }
      if (item.disposition == HermesMediaLocalDisposition.saved) {
        _digest(item.asset.sha256);
        if (item.asset.size == null ||
            item.asset.size! < 1 ||
            item.asset.size! > hermesMediaMaximumBytes) {
          _invalid();
        }
      }
      expected[item.eventId] = item;
    }
    final query = request.query();
    if (request.protocol.protocolVersion == 2) query.remove('deviceId');
    await _control(
      'POST',
      _uri([
        'v1',
        'relay',
        'gateways',
        request.gatewayId,
        'devices',
        request.deviceId,
        'ack',
      ], query: query),
      (raw) {
        final body = _object(raw);
        if (request.protocol.protocolVersion == 3) {
          HermesRelayV3AckResult.fromJson(body);
        }
        _keys(body, const {
          'protocolVersion',
          'deviceGeneration',
          'throughCursor',
          'mediaDispositions',
        });
        if (body['protocolVersion'] is! int ||
            (body['protocolVersion'] != 2 && body['protocolVersion'] != 3) ||
            body['throughCursor'] is! int ||
            body['throughCursor'] != throughCursor ||
            body['deviceGeneration'] != request.deviceGeneration) {
          _invalid();
        }
        final replies = body['mediaDispositions'];
        if (replies is! List || replies.length != expected.length) _invalid();
        final seen = <String>{};
        for (final rawReply in replies) {
          final reply = _object(rawReply);
          _keys(reply, const {'eventId', 'mediaId', 'disposition'});
          final eventId = _string(reply['eventId']);
          final item = expected[eventId];
          if (item == null ||
              !seen.add(eventId) ||
              reply['mediaId'] != item.mediaId ||
              reply['disposition'] != item.disposition.name) {
            _invalid();
          }
        }
        return true;
      },
      data: {
        'throughCursor': throughCursor,
        'mediaDispositions': dispositions
            .map((d) => d.toJson())
            .toList(growable: false),
      },
    );
  }

  @override
  Future<HermesRelayMediaContext> context(HermesRelayMediaRequest request) {
    final query = request.query();
    if (request.protocol.protocolVersion == 2) query.remove('deviceId');
    return _control(
      'GET',
      _uri([
        'v1',
        'relay',
        'gateways',
        request.gatewayId,
        'devices',
        request.deviceId,
        'media-context',
      ], query: query),
      (json) {
        final value = HermesRelayMediaContext.fromJson(_object(json));
        if (!value.matchesRequest(
          gatewayId: request.gatewayId,
          deviceId: request.deviceId,
          deviceGeneration: request.deviceGeneration,
          capabilityRevision: request.capabilityRevision,
        )) {
          _invalid();
        }
        return value;
      },
    );
  }

  @override
  Future<HermesRelayMediaActionStatus> status(
    HermesRelayMediaRequest request,
    String actionId,
  ) => _control('GET', _endpoint(request, ['media-actions', _uuid(actionId)]), (
    json,
  ) {
    final value = HermesRelayMediaActionStatus.fromJson(_object(json));
    if (value.gatewayId != request.gatewayId ||
        value.mediaActionId != actionId) {
      _invalid();
    }
    return value;
  });

  @override
  Future<bool> cancel(HermesRelayMediaRequest request, String actionId) async {
    final token = CancelToken();
    try {
      final response = await _open(
        'DELETE',
        _endpoint(request, ['media-actions', _uuid(actionId)]),
        token,
      );
      final body = await _json(response);
      if (body != null ||
          (response.statusCode != 202 && response.statusCode != 204)) {
        _invalid();
      }
      _verifyIdentity();
      return response.statusCode == 204;
    } finally {
      token.cancel('media cancellation settled');
      _activeRequests.remove(token)?.cancel();
      _requestGateways.remove(token);
    }
  }

  @override
  Future<HermesRelayMessageAccepted> send(
    HermesRelayMediaRequest request,
    HermesRelayMediaSendIntent intent, {
    Future<void> Function()? beforeDispatch,
  }) async {
    // Same contract as the text send: the relay names a first message unless
    // told the switch is off, so a media send states the switch too. Read
    // before `_control` so the caller's dispatch check still runs last.
    final namingEnabled = await _chatNamingEnabled?.call();
    return _control(
      'POST',
      _endpoint(request, ['actions']),
      (json) {
        final value = HermesRelayMessageAccepted.fromJson(_object(json));
        if (value.gatewayId != request.gatewayId ||
            value.channelId != intent.json['channelId'] ||
            value.conversationId != intent.json['conversationId'] ||
            value.messageId != intent.json['clientMessageId']) {
          _invalid();
        }
        return value;
      },
      data: intent.json,
      headers: {
        if (namingEnabled != null)
          'X-Unbound-Chat-Naming-Enabled': '$namingEnabled',
      },
      beforeDispatch: beforeDispatch,
    );
  }

  @override
  Future<HermesRelayMediaActionStatus> upload(
    HermesRelayMediaRequest request, {
    required String actionId,
    required HermesRelayMediaUploadIntent intent,
    required HermesMediaReadLease source,
    Future<void> Function()? beforeDispatch,
  }) async {
    if (source.size != intent.size ||
        source.sha256 != intent.sha256 ||
        intent.deviceId != request.deviceId ||
        intent.deviceGeneration != request.deviceGeneration) {
      _invalid();
    }
    final token = CancelToken();
    final body = _HermesUploadBody(
      source.plaintext,
      intent.size,
      intent.sha256,
    );
    try {
      final response = await _open(
        'POST',
        _endpoint(request, ['media']),
        token,
        data: body.stream,
        beforeDispatch: beforeDispatch,
        headers: intent.headers(actionId),
      );
      final status = HermesRelayMediaActionStatus.fromJson(
        _object(await _json(response)),
      );
      if (!status.matchesUpload(
        gatewayId: request.gatewayId,
        mediaActionId: actionId,
        intent: intent,
      )) {
        _invalid();
      }
      await body.requireVerified();
      _verifyIdentity();
      return status;
    } finally {
      token.cancel('media upload settled');
      _activeRequests.remove(token)?.cancel();
      _requestGateways.remove(token);
      await body.close();
    }
  }

  @override
  Future<void> download(
    HermesRelayMediaRequest request, {
    required String mediaId,
    required String eventId,
    CancelToken? cancelToken,
    required Future<void> Function(Stream<List<int>> bytes) consume,
  }) async {
    if (_incomingResponseOwners.keys.any(
      (token) =>
          token.isCancelled && _requestGateways[token] == request.gatewayId,
    )) {
      throw StateError('Incoming media response remains unsettled');
    }
    if (_incomingResponseOwners.length >= 2) {
      throw StateError('Incoming media response capacity is occupied');
    }
    final token = cancelToken ?? CancelToken();
    final uri = _endpoint(
      request,
      ['media', _uuid(mediaId)],
      extra: {
        'eventId': _uuid(eventId),
        if (request.protocol.protocolVersion == 3)
          'channelId': _uuid(request.channelId),
        if (request.protocol.protocolVersion == 3)
          'conversationId': _uuid(request.conversationId),
      },
    );
    final intent = hermesTransferDispatchIntent(
      'GET',
      uri,
      null,
      cancelToken: token,
    );
    _incomingResponseOwners[token] = intent;
    _requestGateways[token] = request.gatewayId;
    void verifyReceive() {
      _verifyIdentity();
      final cancellation = token.cancelError;
      if (cancellation != null) throw cancellation;
    }

    try {
      verifyReceive();
      final response = await _open('GET', uri, token, dispatchIntent: intent);
      verifyReceive();
      if (response.statusCode != 200) {
        await _json(response);
        verifyReceive();
        _invalid();
      }
      final body = response.data;
      if (body == null || response.headers.value('content-encoding') != null) {
        _invalid();
      }
      verifyReceive();
      final input = StreamIterator<Uint8List>(body.stream);
      var complete = false;
      var count = 0;
      Stream<List<int>> plaintext() async* {
        while (true) {
          verifyReceive();
          final hasNext = await input.moveNext();
          verifyReceive();
          if (!hasNext) break;
          count += input.current.length;
          if (count > hermesMediaMaximumBytes) _invalid();
          yield input.current;
          verifyReceive();
        }
        complete = true;
      }

      try {
        verifyReceive();
        await consume(plaintext());
        verifyReceive();
        if (!complete) _invalid();
        verifyReceive();
      } finally {
        await input.cancel();
      }
    } finally {
      if (!token.isCancelled) token.cancel('media download settled');
      _activeRequests[token]?.cancel();
      await closeHermesIncomingMediaResponse(intent);
      _incomingResponseOwners.remove(token);
      _activeRequests.remove(token);
      _requestGateways.remove(token);
    }
  }
}

/// Bounded HTTP status only; response bodies never enter diagnostics.
final class HermesRelayMediaHttpFailure implements Exception {
  const HermesRelayMediaHttpFailure(
    this.statusCode, {
    this.code,
    this.refusalReason,
    this.retryAfter,
  });
  final HermesRelayErrorCode? code;
  final int? statusCode;
  final Duration? retryAfter;

  /// The relay's validation code for a 4xx refusal, only when it is one of the
  /// known relay codes in [_mediaRefusalReasons]; safe to log as a token.
  final String? refusalReason;
}

/// Relay refusal codes the media routes can return (`relay/src/index.ts`
/// `mapError` and route validation). Anything else is never retained.
const _mediaRefusalReasons = {
  'invalid_request',
  'invalid_media_action_id',
  'invalid_channel_id',
  'invalid_client_message_id',
  'invalid_media_sha256',
  'unsupported_action',
  'unsupported_capabilities',
  'media_sha256_mismatch',
  'media_body_length_mismatch',
  'media_action_not_found',
  'media_action_expired',
  'media_action_conflict',
  'media_action_already_committed',
  'stale_capability_profile',
  'device_generation_mismatch',
};

String? _mediaRefusalReason(List<int> bytes) {
  try {
    final body = jsonDecode(utf8.decode(bytes));
    if (body is! Map<String, Object?>) return null;
    final error = body['error'];
    return error is String && _mediaRefusalReasons.contains(error)
        ? error
        : null;
    // log-hygiene: ignore arbitrary error bodies are represented by the HTTP status only
  } on FormatException {
    return null;
  }
}

HermesRelayErrorCode? _mediaRecoveryErrorCode(List<int> bytes) {
  try {
    final body = jsonDecode(utf8.decode(bytes));
    return parseHermesRelayTransportErrorCode(body);
    // log-hygiene: ignore arbitrary error bodies are represented by the HTTP status only
  } on FormatException {
    return null;
  }
}

final class _DigestSink implements Sink<Digest> {
  String? value;
  @override
  void add(Digest digest) => value = digest.toString();
  @override
  void close() {}
}

final class _HermesUploadBody {
  _HermesUploadBody(Stream<List<int>> source, this.size, this.sha256) {
    _hash = crypto.sha256.startChunkedConversion(_digest);
    _stream = StreamController<Uint8List>(
      sync: true,
      onListen: () {
        _subscription = source.listen(
          (chunk) {
            _count += chunk.length;
            if (_count > size) {
              _stream.addError(
                const FormatException('Media upload size mismatch'),
              );
              return;
            }
            _hash.add(chunk);
            _stream.add(Uint8List.fromList(chunk));
          },
          onError: _stream.addError,
          onDone: () {
            _hash.close();
            _verified = _count == size && _digest.value == sha256;
            if (!_verified) {
              _stream.addError(
                const FormatException('Media upload integrity mismatch'),
              );
            }
            unawaited(_stream.close());
          },
        );
      },
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      onCancel: close,
    );
  }
  final int size;
  final String sha256;
  final _digest = _DigestSink();
  late final ByteConversionSink _hash;
  late final StreamController<Uint8List> _stream;
  StreamSubscription<List<int>>? _subscription;
  Future<void>? _closing;
  int _count = 0;
  bool _verified = false;
  Stream<Uint8List> get stream => _stream.stream;
  Future<void> close() =>
      _closing ??= _subscription?.cancel() ?? Future.value();
  Future<void> requireVerified() async {
    if (!_verified) {
      throw const FormatException('Media upload did not reach verified EOF');
    }
  }
}

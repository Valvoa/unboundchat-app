// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection' show UnmodifiableListView;
import 'dart:convert';
import 'dart:io' show HttpClient, SocketException, WebSocketException;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart'
    show WebSocketChannelException;

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../core/errors/exceptions.dart';
import '../cloud/cloud_grant_headers.dart';
import '../logging/socket_fault.dart';
import '../sync/sync_identity_guard.dart';
import 'hermes_e2e_gateway_store.dart' show HermesLegacyRouteBlocked;
import '../../core/utils/log_ref.dart';
import 'hermes_relay_capabilities.dart';
import 'hermes_relay_connector.dart';
import 'hermes_relay_wire.dart';
import 'hermes_relay_protocol.dart';
import 'hermes_relay_protocol_v3.dart';
import 'hermes_conversation_wire.dart';
import '../../features/hermes/hermes_conversation_repository.dart';
import '../../features/hermes/hermes_conversation_address.dart';
import 'hermes_relay_media.dart';
import '../../features/hermes/hermes_messenger.dart';
import 'hermes_transfer_admission.dart';
import 'hermes_push_token.dart';

export 'hermes_push_token.dart';

part 'hermes_relay_protocol_client.dart';
part 'hermes_relay_conversations.dart';
part 'hermes_relay_management.dart';
part 'hermes_relay_transport_errors.dart';

const _relayRequestTimeout = Duration(seconds: 15);
const _relaySocketConnectTimeout = Duration(seconds: 15);
const _relaySocketCleanupTimeout = Duration(seconds: 1);
const _relayMaximumAppJsonBytes = 128 * 1024;

abstract interface class HermesRelayAuthSession {
  Future<bool> ensureValidToken();

  String? currentAccessToken();

  void verifyIdentity();
}

abstract interface class HermesRelayTransport {
  Future<List<HermesRelayGateway>> listActiveGateways();

  Future<List<HermesRelayChannel>> listChannels(String gatewayId);

  Future<HermesRelayDevice> registerDevice(String gatewayId, String deviceId);

  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  });

  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  });

  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  });

  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  });

  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  });

  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  });
}

/// Foreground-only minting, separate from ordinary registration replies.
abstract interface class HermesPreviewTransport {
  Future<HermesPreviewCredential> mintPreviewCredential(
    String gatewayId,
    String deviceId,
  );
}

/// Opaque preview authority. Never print or persist this value in Dart.
final class HermesPreviewCredential {
  const HermesPreviewCredential(this.credential, this.expiresAt);

  final String credential;
  final int expiresAt;
}

/// Optional protocol-v2 operations gated by a server capability profile.
abstract interface class HermesRelayRichTransport {
  Future<HermesRelayQualifiedTopology> listQualifiedChannels({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  });

  Future<HermesRelayCapabilityProfile> getCapabilityProfile({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required HermesRelayProtocolDescriptor protocol,
  });

  Future<HermesRelayCapabilityProfileUpdate> putCapabilityProfile({
    required String gatewayId,
    required HermesRelayCapabilityProfileMutation mutation,
    required HermesRelayProtocolDescriptor protocol,
  });

  Future<HermesRelayMessageAccepted> submitReply({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendReplyAction action,
  });

  Future<HermesRelayPromptAnswerAccepted> answerPrompt({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelayAnswerPromptAction action,
  });

  Future<HermesRelayStopRequested> requestLiveStop({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelayStopRunAction action,
  });

  Future<HermesRelayEventPageV2> pageRichEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required Set<HermesRelayProtocolCapability> effectiveCapabilities,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  });

  Future<HermesRelayLiveSocket> openRichLive({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  });
}

/// A fully validated rich mutation result whose caller lost local ownership.
final class HermesRelayRichResponseWithoutIdentity<T> implements Exception {
  const HermesRelayRichResponseWithoutIdentity(this.result);

  final T result;
}

abstract interface class HermesRelaySocketConnector {
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  });
}

/// Optional close metadata; synthetic transports may have no close code.
abstract interface class HermesRelaySocketCloseInfo {
  /// The peer close code, or null while the outcome is unknown.
  int? get closeCode;
}

abstract interface class HermesRelayLiveSocket {
  Future<void> get ready;

  Stream<Object?> get frames;

  Future<void> close();
}

/// Authenticated HTTP and WebSocket client for the Hermes app relay contract.
final class HermesRelayClient
    with
        _HermesRelayProtocolClientMixin,
        _HermesRelayManagementClientMixin,
        _HermesRelayConversationClientMixin
    implements
        HermesRelayTransport,
        HermesPreviewTransport,
        HermesRelayVersionedTransport,
        HermesRelayRichTransport,
        HermesRelayManagementTransport,
        HermesRelayMediaTransportOwner {
  @override
  late final HermesRelayMediaTransport media = HermesRelayMediaHttp(
    dio: _dio,
    bearer: _freshBearer,
    verifyIdentity: _auth.verifyIdentity,
    uri: _uri,
    requireLegacy: _requireLegacy,
    serviceGrant: _serviceGrant,
    chatNamingEnabled: _chatNamingEnabled,
  );

  HermesRelayClient({
    required Uri baseUri,
    required Dio dio,
    required HermesRelayAuthSession auth,
    HermesRelaySocketConnector? socketConnector,
    HermesRelayConnector? connector,
    DateTime Function()? now,
    Future<void> Function(String)? requireLegacy,
    CloudGrantTokenSource? serviceGrant,
    FutureOr<bool> Function()? chatNamingEnabled,
  }) : _baseUri = _validatedBaseUri(baseUri),
       _dio = dio,
       _auth = auth,
       _requireLegacy = requireLegacy,
       _serviceGrant = serviceGrant,
       _chatNamingEnabled = chatNamingEnabled,
       _now = now ?? DateTime.now,
       _connector = connector ?? HermesRelayConnector(origin: baseUri) {
    _socketConnector = socketConnector ?? _IoSocketConnector(_connector);
    final adapter = _dio.httpClientAdapter;
    if (adapter is IOHttpClientAdapter) {
      adapter.createHttpClient = _connector.createHttpClient;
    }
    _dio.options.connectTimeout ??= _relayRequestTimeout;
    _dio.httpClientAdapter = HermesTransferHttpClientAdapter(
      delegate: _dio.httpClientAdapter,
      baseUri: _baseUri,
    );
  }

  final Future<void> Function(String)? _requireLegacy;
  final CloudGrantTokenSource? _serviceGrant;
  final FutureOr<bool> Function()? _chatNamingEnabled;

  Future<void> _requireLegacyUri(Uri uri) async {
    final segments = uri.pathSegments;
    final index = segments.indexOf('gateways');
    if (index >= 0 && index + 1 < segments.length) {
      await _requireLegacy?.call(segments[index + 1]);
    }
  }

  final Uri _baseUri;
  final Dio _dio;
  @override
  final HermesRelayAuthSession _auth;
  final DateTime Function() _now;
  final HermesRelayConnector _connector;
  late final HermesRelaySocketConnector _socketConnector;

  @override
  Uri _managementUri(List<String> suffix) => _uri(suffix);

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    final (rows, relayComplete) = _gatewayListReply(
      await _request('GET', _uri(const ['v1', 'relay', 'gateways'])),
    );
    final gateways = <HermesRelayGateway>[];
    var complete = relayComplete;
    for (final value in rows) {
      final HermesRelayGateway gateway;
      try {
        gateway = HermesRelayGateway.fromJson(_object(value));
        // log-hygiene: ignore _reportGatewayReadFailure emits the typed gateway diagnostic.
      } on HermesRelayWireException catch (error) {
        complete = false;
        _reportGatewayReadFailure(
          error,
          stage: 'gateway',
          gatewayId: value is Map && value['gatewayId'] is String
              ? value['gatewayId'] as String
              : null,
        );
        continue;
      }
      if (!gateway.active) continue;
      try {
        // Filter protected routes before per-gateway startup. The HTTP guard
        // remains in place for all later operations and pairing races.
        await _requireLegacy?.call(gateway.gatewayId);
        // log-hygiene: ignore _reportGatewayReadFailure emits the typed route refusal.
      } on HermesLegacyRouteBlocked catch (error) {
        _reportGatewayReadFailure(
          error,
          stage: 'legacy_eligibility',
          gatewayId: gateway.gatewayId,
        );
        continue;
      }
      _auth.verifyIdentity();
      gateways.add(gateway);
    }
    return HermesRelayListing(gateways, complete: complete);
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async {
    final json = _object(
      await _request(
        'GET',
        _uri(['v1', 'relay', 'gateways', _id(gatewayId), 'channels']),
      ),
      const {'channels'},
    );
    final channels = _list(json['channels'])
        .map((value) => HermesRelayChannel.fromJson(_object(value)))
        .toList(growable: false);
    if (channels.any((channel) => channel.gatewayId != gatewayId)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return List.unmodifiable(channels);
  }

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async {
    final json = _object(
      await _request(
        'POST',
        _uri(['v1', 'relay', 'gateways', _id(gatewayId), 'devices']),
        data: {'deviceId': _id(deviceId)},
      ),
    );
    final device = HermesRelayDevice.fromJson(json);
    if (device.deviceId != deviceId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return device;
  }

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async {
    final submission = HermesRelaySubmission.fromJson(
      _object(
        await _request(
          'POST',
          _uri(['v1', 'relay', 'gateways', _id(gatewayId), 'messages']),
          data: {
            'channelId': _id(channelId),
            'clientMessageId': _id(clientMessageId),
            'text': _text(text),
          },
        ),
      ),
    );
    if (submission.gatewayId != gatewayId ||
        submission.channelId != channelId ||
        submission.messageId != clientMessageId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    return submission;
  }

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async {
    if (afterCursor < 0 || afterCursor > 9007199254740991) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    if (limit < 1 || limit > 100) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    final page = HermesRelayEventPage.fromJson(
      _object(
        await _requestEventPage(
          'GET',
          _uri(
            ['v1', 'relay', 'gateways', _id(gatewayId), 'events'],
            query: {
              'deviceId': _id(deviceId),
              'after': '$afterCursor',
              'limit': '$limit',
            },
          ),
        ),
      ),
    );
    final invalidAdvance = page.events.isEmpty
        ? page.nextCursor != afterCursor
        : page.nextCursor <= afterCursor ||
              page.events.any((event) => event.sequence <= afterCursor);
    if (page.events.any((event) => event.gatewayId != gatewayId) ||
        invalidAdvance) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    return page;
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {
    if (throughCursor <= 0 || throughCursor > 9007199254740991) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    final json = _object(
      await _request(
        'POST',
        _uri([
          'v1',
          'relay',
          'gateways',
          _id(gatewayId),
          'devices',
          _id(deviceId),
          'ack',
        ]),
        data: {'throughCursor': throughCursor},
      ),
      const {'throughCursor'},
    );
    if (_positiveSafeInt(json['throughCursor']) != throughCursor) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
  }

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    final uri = _uri(
      ['v1', 'relay', 'gateways', _id(gatewayId), 'live'],
      query: {'deviceId': _id(deviceId)},
    ).replace(scheme: _baseUri.scheme == 'https' ? 'wss' : 'ws');
    return _connectLive(uri);
  }

  @override
  Future<HermesRelayLiveSocket> openRichLive({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  }) {
    _nonNegativeSafeInt(capabilityRevision);
    final uri = _uri(
      ['v1', 'relay', 'gateways', _id(gatewayId), 'live'],
      query: {
        'protocolVersion': '${protocol.protocolVersion}',
        'accept': _v2CapabilityOffer(protocol),
        'deviceId': _id(deviceId),
        'deviceGeneration': _id(deviceGeneration),
        'capabilityRevision': '$capabilityRevision',
      },
    ).replace(scheme: _baseUri.scheme == 'https' ? 'wss' : 'ws');
    return _connectLive(uri);
  }

  Future<HermesRelayLiveSocket> _connectLive(Uri uri) async {
    await _requireLegacyUri(uri);
    final bearer = await _freshBearer();
    HermesRelayLiveSocket? socket;
    try {
      socket = _socketConnector.connect(
        uri: uri,
        headers: {'Authorization': 'Bearer $bearer'},
        connectTimeout: _relaySocketConnectTimeout,
      );
      await socket.ready;
    } on Object catch (error, stackTrace) {
      if (socket != null) await _closeSocketBestEffort(socket);
      final transportError = _liveSocketTransportError(error);
      if (identical(transportError, error)) rethrow;
      Error.throwWithStackTrace(transportError, stackTrace);
    }
    try {
      _auth.verifyIdentity();
    } on Object {
      await _closeSocketBestEffort(socket);
      rethrow;
    }
    return socket;
  }

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    token.validate();
    await _request(
      'PUT',
      _pushTokenUri(gatewayId, deviceId),
      data: {
        'provider': token.provider.wireName,
        'token': token.value,
        if (token.environment != null) 'environment': token.environment!,
        if (token.topic != null) 'topic': token.topic!,
      },
    );
  }

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) => _request('DELETE', _pushTokenUri(gatewayId, deviceId));

  @override
  Future<HermesPreviewCredential> mintPreviewCredential(
    String gatewayId,
    String deviceId,
  ) async {
    await _requireLegacy?.call(gatewayId);
    final bearer = await _freshBearer();
    late final Response<Object?> response;
    try {
      response = await _dio.requestUri<Object?>(
        _uri([
          'v1',
          'relay',
          'gateways',
          _id(gatewayId),
          'devices',
          _id(deviceId),
          'preview-credential',
        ]),
        options: Options(
          method: 'POST',
          headers: {'Authorization': 'Bearer $bearer'},
          followRedirects: false,
          // Optional rollout failures are reported once by the preview owner.
          validateStatus: (status) => status != null,
          sendTimeout: _relayRequestTimeout,
          receiveTimeout: _relayRequestTimeout,
        ),
      );
    } on DioException catch (error) {
      throw _relayTransportError(
        error,
        now: _now(),
        requestStage: HermesRelayRequestStage.device,
      );
    }
    _auth.verifyIdentity();
    if (response.statusCode != 200) {
      throw HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: response.statusCode,
        requestStage: HermesRelayRequestStage.device,
      );
    }
    final json = _object(response.data);
    _exactKeys(json, const {'credential', 'expiresAt'});
    final credential = json['credential'];
    final expiresAt = _positiveSafeInt(json['expiresAt']);
    if (credential is! String ||
        credential.isEmpty ||
        credential.length > 512 ||
        expiresAt <= _now().millisecondsSinceEpoch) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesPreviewCredential(credential, expiresAt);
  }

  Uri _pushTokenUri(String gatewayId, String deviceId) => _uri([
    'v1',
    'relay',
    'gateways',
    _id(gatewayId),
    'devices',
    _id(deviceId),
    'push-token',
  ]);

  @override
  Future<Object?> _request(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    void Function()? guard,
  }) async {
    final response = await _sendRequest(method, uri, data: data, guard: guard);
    _auth.verifyIdentity();
    return response.data;
  }

  @override
  Future<Object?> _requestEventPage(String method, Uri uri) async {
    await _requireLegacyUri(uri);
    final bearer = await _freshBearer();
    final requestCancellation = CancelToken();
    late final Response<ResponseBody> response;
    try {
      response = await _dio.requestUri<ResponseBody>(
        uri,
        cancelToken: requestCancellation,
        options: Options(
          method: method,
          headers: {'Authorization': 'Bearer $bearer'},
          responseType: ResponseType.stream,
          validateStatus: (status) => status != null,
          sendTimeout: _relayRequestTimeout,
          receiveTimeout: _relayRequestTimeout,
        ),
      );
    } on DioException catch (error) {
      throw _relayTransportError(
        error,
        now: _now(),
        requestStage: HermesRelayRequestStage.events,
      );
    }
    final statusCode = response.statusCode;
    final body = response.data;
    if (statusCode == null || body == null) {
      requestCancellation.cancel('relay event response was incomplete');
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
        requestStage: HermesRelayRequestStage.events,
      );
    }

    final successfulStatus = statusCode >= 200 && statusCode < 300;
    Object? decoded;
    try {
      final bytes = await _readBoundedEventBody(body, requestCancellation);
      decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
    } on TimeoutException {
      if (successfulStatus) {
        throw const HermesRelayTransportException(
          HermesRelayTransportFailure.timedOut,
          requestStage: HermesRelayRequestStage.events,
          socketFault: SocketFaultKind.timeout,
        );
      }
    } on HermesRelayTransportException {
      if (successfulStatus) rethrow;
    } on HermesRelayWireException {
      if (successfulStatus) rethrow;
    } on Object {
      if (successfulStatus) {
        throw const HermesRelayWireException(
          HermesRelayWireFailure.invalidShape,
        );
      }
    }
    if (!successfulStatus) {
      throw HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: statusCode,
        requestStage: HermesRelayRequestStage.events,
        code: _parseHermesRelayErrorCode(decoded),
        retryAfter: _parseHermesRetryAfter(
          response.headers.value('retry-after'),
          now: _now(),
        ),
      );
    }
    _auth.verifyIdentity();
    return decoded;
  }

  Future<Uint8List> _readBoundedEventBody(
    ResponseBody body,
    CancelToken requestCancellation,
  ) {
    final result = Completer<Uint8List>();
    final bytes = BytesBuilder(copy: false);
    var byteCount = 0;
    var failureStarted = false;
    Timer? timer;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (result.isCompleted || failureStarted) return;
      failureStarted = true;
      timer?.cancel();
      requestCancellation.cancel('relay event body abandoned');
      scheduleMicrotask(() {
        if (!result.isCompleted) {
          result.completeError(error, stackTrace ?? StackTrace.current);
        }
      });
    }

    body.stream.listen(
      (chunk) {
        if (result.isCompleted || failureStarted) return;
        byteCount += chunk.length;
        if (byteCount > _relayMaximumAppJsonBytes) {
          fail(
            const HermesRelayWireException(HermesRelayWireFailure.invalidShape),
          );
          return;
        }
        bytes.add(chunk);
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncHermesSessionTimedOut
              : LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_relay_client',
            operation: 'read_bounded_event_body',
            category: 'sync',
          ),
        );

        if (error is DioException) {
          fail(
            _relayTransportError(
              error,
              now: _now(),
              requestStage: HermesRelayRequestStage.events,
            ),
            stackTrace,
          );
        } else {
          fail(
            const HermesRelayTransportException(
              HermesRelayTransportFailure.networkUnavailable,
            ),
            stackTrace,
          );
        }
      },
      onDone: () {
        if (!result.isCompleted && !failureStarted) {
          result.complete(bytes.takeBytes());
        }
      },
    );
    timer = Timer(
      _relayRequestTimeout,
      () => fail(TimeoutException('relay event body timed out')),
    );
    return result.future.whenComplete(() => timer?.cancel());
  }

  @override
  Future<T> _managementRequest<T>(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    required T Function(Object? response) validateResponse,
  }) async {
    final response = await _sendRequest(method, uri, data: data);
    final validated = validateResponse(response.data);
    try {
      _auth.verifyIdentity();
    } on SyncOwnershipException {
      throw HermesRelayManagementResponseWithoutIdentity(validated);
    }
    return validated;
  }

  @override
  Future<T> _richRequest<T>(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    required T Function(Object? response) validateResponse,
  }) async {
    final response = await _sendRequest(method, uri, data: data);
    final validated = validateResponse(response.data);
    try {
      _auth.verifyIdentity();
    } on SyncOwnershipException {
      throw HermesRelayRichResponseWithoutIdentity<T>(validated);
    }
    return validated;
  }

  Future<Response<Object?>> _sendRequest(
    String method,
    Uri uri, {
    Map<String, Object?>? data,
    void Function()? guard,
  }) async {
    await _requireLegacyUri(uri);
    final bearer = await _freshBearer();
    final grantHeaders = _serviceGrant == null
        ? const <String, String>{}
        : await cloudGrantHeaders(_serviceGrant);
    if (_serviceGrant != null) _auth.verifyIdentity();
    final namingEnabled = method == 'POST' && uri.pathSegments.last == 'actions'
        ? await _chatNamingEnabled?.call()
        : null;
    if (namingEnabled != null) {
      _auth.verifyIdentity();
      _recordChatNamingPreference(namingEnabled);
    }
    guard?.call(); // After the last await: the caller's final dispatch check.
    try {
      return await _dio.requestUri<Object?>(
        uri,
        data: data,
        options: Options(
          method: method,
          extra: hermesTransferDispatchIntent(method, uri, data),
          headers: {
            'Authorization': 'Bearer $bearer',
            ...grantHeaders,
            if (namingEnabled != null)
              'X-Unbound-Chat-Naming-Enabled': '$namingEnabled',
            if (data != null)
              Headers.contentTypeHeader: Headers.jsonContentType,
          },
          sendTimeout: _relayRequestTimeout,
          receiveTimeout: _relayRequestTimeout,
        ),
      );
    } on DioException catch (error) {
      throw _relayTransportError(
        error,
        now: _now(),
        requestStage: _relayRequestStage(uri),
      );
    }
  }

  Future<String> _freshBearer() async {
    _auth.verifyIdentity();
    if (!await _auth.ensureValidToken()) {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.unauthenticated,
        requestStage: HermesRelayRequestStage.authentication,
      );
    }
    _auth.verifyIdentity();
    final bearer = _auth.currentAccessToken();
    if (bearer == null || bearer.isEmpty) {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.unauthenticated,
        requestStage: HermesRelayRequestStage.authentication,
      );
    }
    return bearer;
  }

  @override
  Uri _uri(List<String> suffix, {Map<String, String>? query}) {
    final prefix = _baseUri.pathSegments.toList(growable: true);
    while (prefix.isNotEmpty && prefix.last.isEmpty) {
      prefix.removeLast();
    }
    return _baseUri.replace(
      pathSegments: [...prefix, ...suffix],
      queryParameters: query,
    );
  }
}

HermesRelayTransportException _relayTransportError(
  DioException error, {
  required DateTime now,
  HermesRelayRequestStage requestStage = HermesRelayRequestStage.unknown,
}) {
  if (error.error is HermesMessengerException) throw error.error!;
  final failure = switch (error.type) {
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout ||
    DioExceptionType.transformTimeout => HermesRelayTransportFailure.timedOut,
    DioExceptionType.badResponse => HermesRelayTransportFailure.remoteRejected,
    _ when error.error is FormatException =>
      HermesRelayTransportFailure.remoteRejected,
    _ => HermesRelayTransportFailure.networkUnavailable,
  };
  return HermesRelayTransportException(
    failure,
    requestStage: requestStage,
    socketFault: socketFaultKind(error),
    malformedResponse: error.error is FormatException,
    statusCode: error.response?.statusCode,
    code: _parseHermesRelayErrorCode(error.response?.data),
    retryAfter: _parseHermesRetryAfter(
      error.response?.headers.value('retry-after'),
      now: now,
    ),
  );
}

Future<void> _closeSocketBestEffort(HermesRelayLiveSocket socket) async {
  try {
    await socket.close().timeout(_relaySocketCleanupTimeout, onTimeout: () {});
    // log-hygiene: ignore best-effort cleanup must preserve the original transport or identity failure
  } on Object {
    // Cleanup must not replace the transport or identity failure being handled.
  }
}

HermesRelayTransportException _liveSocketTransportError(Object error) {
  Object cause = error;
  while (cause is WebSocketChannelException && cause.inner != null) {
    final inner = cause.inner!;
    if (identical(inner, cause)) break;
    cause = inner;
  }
  if (cause is HermesRelayTransportException) return cause;
  if (cause is TimeoutException ||
      (cause is SocketException &&
          cause.message.startsWith('HTTP connection timed out'))) {
    return const HermesRelayTransportException(
      HermesRelayTransportFailure.timedOut,
      requestStage: HermesRelayRequestStage.live,
      socketFault: SocketFaultKind.timeout,
    );
  }
  if (cause is WebSocketException && cause.httpStatusCode != null) {
    return HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: cause.httpStatusCode,
      requestStage: HermesRelayRequestStage.live,
    );
  }
  return HermesRelayTransportException(
    HermesRelayTransportFailure.networkUnavailable,
    requestStage: HermesRelayRequestStage.live,
    socketFault: socketFaultKind(cause),
  );
}

/// Active-state projection of one relay gateway visible to the current user.
final class HermesRelayGateway {
  const HermesRelayGateway({
    required this.gatewayId,
    required this.active,
    this.connected = false,
  });

  factory HermesRelayGateway.fromJson(Map<String, Object?> json) {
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
    if (json['connected'] is! bool) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    for (final key in const [
      'createdAt',
      'channelCount',
      'deviceCount',
      'queuedMessageCount',
      'undeliveredEventCount',
      'undeliveredBytes',
    ]) {
      _nonNegativeSafeInt(json[key]);
    }
    final state = json['state'];
    if (state != 'active' && state != 'deleted') {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesRelayGateway(
      gatewayId: _id(json['gatewayId']),
      active: state == 'active',
      connected: json['connected'] as bool,
    );
  }

  final String gatewayId;
  final bool active;

  /// Whether the relay reported the agent's server connected in this list.
  final bool connected;
}

/// Relay channel metadata used to bind a local Hermes conversation.
final class HermesRelayChannel {
  const HermesRelayChannel({
    required this.gatewayId,
    required this.channelId,
    required this.displayName,
    required this.archived,
  });

  factory HermesRelayChannel.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {
      'gatewayId',
      'channelId',
      'displayName',
      'archived',
      'home',
      'createdAt',
    });
    final displayName = json['displayName'];
    if (displayName is! String || displayName.isEmpty) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    if (json['archived'] is! bool || json['home'] is! bool) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    _nonNegativeSafeInt(json['createdAt']);
    return HermesRelayChannel(
      gatewayId: _id(json['gatewayId']),
      channelId: _id(json['channelId']),
      displayName: displayName,
      archived: json['archived'] as bool,
    );
  }

  final String gatewayId;
  final String channelId;
  final String displayName;
  final bool archived;
}

/// Strict linked-topology response bound to one recipient profile revision.
final class HermesRelayQualifiedTopology {
  HermesRelayQualifiedTopology._({
    required this.deviceGeneration,
    required this.capabilityRevision,
    required List<HermesRelayQualifiedChannel> channels,
  }) : channels = List.unmodifiable(channels);

  factory HermesRelayQualifiedTopology.fromJson(
    Map<String, Object?> json, {
    required String expectedGatewayId,
    required String expectedDeviceGeneration,
    required int expectedCapabilityRevision,
  }) {
    _exactKeys(json, const {
      'protocolVersion',
      'deviceGeneration',
      'capabilityRevision',
      'channels',
    });
    if (json['protocolVersion'] != 2 && json['protocolVersion'] != 3) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    final deviceGeneration = _canonicalUuid(json['deviceGeneration']);
    final capabilityRevision = _nonNegativeSafeInt(json['capabilityRevision']);
    if (deviceGeneration != expectedDeviceGeneration ||
        capabilityRevision != expectedCapabilityRevision) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    final channels = _list(json['channels'])
        .map(
          (value) => HermesRelayQualifiedChannel.fromJson(
            _object(value),
            expectedGatewayId: expectedGatewayId,
          ),
        )
        .toList(growable: false);
    return HermesRelayQualifiedTopology._(
      deviceGeneration: deviceGeneration,
      capabilityRevision: capabilityRevision,
      channels: channels,
    );
  }

  final String deviceGeneration;
  final int capabilityRevision;
  final List<HermesRelayQualifiedChannel> channels;
}

/// One strict seven-field row from the qualified channel endpoint.
final class HermesRelayQualifiedChannel {
  const HermesRelayQualifiedChannel._({
    required this.gatewayId,
    required this.channelId,
    required this.displayName,
    required this.archived,
    required this.home,
    required this.createdAt,
    required this.parentChannelId,
  });

  factory HermesRelayQualifiedChannel.fromJson(
    Map<String, Object?> json, {
    required String expectedGatewayId,
  }) {
    _exactKeys(json, const {
      'gatewayId',
      'channelId',
      'displayName',
      'archived',
      'home',
      'createdAt',
      'parentChannelId',
    });
    final gatewayId = _id(json['gatewayId']);
    final displayName = json['displayName'];
    final archived = json['archived'];
    final home = json['home'];
    final rawParentChannelId = json['parentChannelId'];
    if (gatewayId != expectedGatewayId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    if (displayName is! String ||
        displayName.isEmpty ||
        archived is! bool ||
        home is! bool ||
        (rawParentChannelId != null && rawParentChannelId is! String)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    return HermesRelayQualifiedChannel._(
      gatewayId: gatewayId,
      channelId: _id(json['channelId']),
      displayName: displayName,
      archived: archived,
      home: home,
      createdAt: _nonNegativeSafeInt(json['createdAt']),
      parentChannelId: rawParentChannelId == null
          ? null
          : _id(rawParentChannelId),
    );
  }

  final String gatewayId;
  final String channelId;
  final String displayName;
  final bool archived;
  final bool home;
  final int createdAt;
  final String? parentChannelId;
}

/// Registered relay device and its authoritative lifecycle marker.
final class HermesRelayDevice {
  const HermesRelayDevice({required this.deviceId, required this.createdAt});

  factory HermesRelayDevice.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {'deviceId', 'createdAt'});
    return HermesRelayDevice(
      deviceId: _id(json['deviceId']),
      createdAt: _nonNegativeSafeInt(json['createdAt']),
    );
  }

  final String deviceId;
  final int createdAt;
}

/// Relay-assigned identities returned for an accepted outbound message.
final class HermesRelaySubmission {
  const HermesRelaySubmission({
    required this.gatewayId,
    required this.channelId,
    required this.messageId,
    required this.bufferId,
    required this.eventId,
    required this.sequence,
  });

  factory HermesRelaySubmission.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {
      'gatewayId',
      'channelId',
      'messageId',
      'bufferId',
      'eventId',
      'sequence',
    });
    return HermesRelaySubmission(
      gatewayId: _id(json['gatewayId']),
      channelId: _id(json['channelId']),
      messageId: _id(json['messageId']),
      bufferId: _id(json['bufferId']),
      eventId: _id(json['eventId']),
      sequence: _positiveSafeInt(json['sequence']),
    );
  }

  final String gatewayId;
  final String channelId;
  final String messageId;
  final String bufferId;
  final String eventId;
  final int sequence;
}

/// Strictly ordered relay event page and its next receive cursor.
final class HermesRelayEventPage {
  const HermesRelayEventPage({required this.events, required this.nextCursor});

  factory HermesRelayEventPage.fromJson(Map<String, Object?> json) {
    _exactKeys(json, const {'events', 'nextCursor'});
    final events = _list(json['events'])
        .map((value) => HermesRelayEventDto.fromJson(_object(value)))
        .toList(growable: false);
    var prior = 0;
    for (final event in events) {
      if (event.sequence <= prior) {
        throw const HermesRelayWireException(
          HermesRelayWireFailure.invalidSequence,
        );
      }
      prior = event.sequence;
    }
    final nextCursor = _nonNegativeSafeInt(json['nextCursor']);
    if (events.isNotEmpty && nextCursor != events.last.sequence) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    return HermesRelayEventPage(
      events: List.unmodifiable(events),
      nextCursor: nextCursor,
    );
  }

  final List<HermesRelayEventDto> events;
  final int nextCursor;
}

final class _IoSocketConnector implements HermesRelaySocketConnector {
  const _IoSocketConnector(this._connector);
  final HermesRelayConnector _connector;

  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) {
    final client = _connector.createHttpClient()
      ..connectionTimeout = connectTimeout;
    return _IoLiveSocket(
      IOWebSocketChannel.connect(
        // Uri has no default port for wss/ws. Otherwise WebSocket.connect
        // forwards an explicit port 0 to HttpClient.connectionFactory.
        uri.replace(port: _connector.origin.port),
        headers: headers,
        connectTimeout: connectTimeout,
        pingInterval: const Duration(seconds: 30),
        customClient: client,
      ),
      client,
    );
  }
}

final class _IoLiveSocket
    implements HermesRelayLiveSocket, HermesRelaySocketCloseInfo {
  const _IoLiveSocket(this._channel, this._client);

  @override
  int? get closeCode => _channel.closeCode;

  final IOWebSocketChannel _channel;
  final HttpClient _client;

  @override
  Future<void> get ready => _channel.ready;

  @override
  Stream<Object?> get frames => _channel.stream;

  @override
  Future<void> close() async {
    _client.close(force: true);
    await _channel.sink.close(1000, 'client_dispose');
  }
}

Uri _validatedBaseUri(Uri uri) {
  if (!_isAllowedRelayBaseUri(uri)) {
    throw ArgumentError.value(uri, 'baseUri', 'invalid relay base URI');
  }
  return uri;
}

/// Parses a non-secret relay endpoint while refusing plaintext remote hosts.
Uri? parseHermesRelayBaseUri(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  return uri != null && _isAllowedRelayBaseUri(uri) ? uri : null;
}

bool _isAllowedRelayBaseUri(Uri uri) {
  if (uri.host.isEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.userInfo.isNotEmpty) {
    return false;
  }
  if (uri.scheme == 'https') return true;
  if (uri.scheme != 'http') return false;
  final host = uri.host.toLowerCase();
  return host == 'localhost' || host == '127.0.0.1' || host == '::1';
}

Map<String, Object?> _object(Object? value, [Set<String>? expectedKeys]) {
  if (value is! Map) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (entry.key is! String) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    result[entry.key as String] = entry.value;
  }
  if (expectedKeys != null) _exactKeys(result, expectedKeys);
  return result;
}

List<Object?> _list(Object? value) {
  if (value is! List) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  return value.cast<Object?>();
}

void _exactKeys(Map<String, Object?> value, Set<String> expected) {
  if (value.keys.toSet().difference(expected).isNotEmpty ||
      expected.difference(value.keys.toSet()).isNotEmpty) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
}

String _id(Object? value) {
  if (value is! String || value.isEmpty || value.runes.length > 200) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return value;
}

String _canonicalUuid(Object? value) {
  final parsed = _id(value);
  if (!RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    caseSensitive: false,
  ).hasMatch(parsed)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return parsed;
}

String _promptId(Object? value) {
  final parsed = _id(value);
  if (!RegExp(r'^[0-9a-f]{6}\.[0-9a-f]{8}$').hasMatch(parsed)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return parsed;
}

String _promptOptionId(Object? value) {
  final parsed = _id(value);
  if (!RegExp(r'^[A-Za-z0-9_.-]{1,32}$').hasMatch(parsed)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return parsed;
}

String _text(Object? value) {
  if (value is! String || value.isEmpty || value.runes.length > 4096) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidContent);
  }
  return value;
}

int _positiveSafeInt(Object? value) {
  final parsed = _nonNegativeSafeInt(value);
  if (parsed == 0) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return parsed;
}

int _nonNegativeSafeInt(Object? value) {
  if (value is! int || value < 0 || value > 9007199254740991) {
    throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidSequence,
    );
  }
  return value;
}

void _reportGatewayReadFailure(
  Object error, {
  required String stage,
  String? gatewayId,
}) {
  AppLogger.instance.event(
    LogEvents.apiHermesManagementDegraded,
    fields: {
      if (error is LoggableError) ...error.fields,
      'operation': LogValue.token('refresh'),
      'reason': LogValue.token('gateway_unreadable'),
      'requestStage': LogValue.token(stage),
      'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
      'errorCode': LogValue.errorCode(
        error is HermesLegacyRouteBlocked
            ? error.errorCode
            : AppErrorCode.hermesManagementGatewayUnreadable,
      ),
      'errorRuntimeType': LogValue.errorType(error),
    },
  );
}

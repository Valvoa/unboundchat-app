// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';

Map<String, Object?> sample(String name) => Map<String, Object?>.from(
  (jsonDecode(
            File(
              'relay/test/fixtures/app-contract/v3-$name.json',
            ).readAsStringSync(),
          )
          as Map)['sample']
      as Map,
);
const device = '11111111-1111-4111-8111-111111111111';
const generation = '22222222-2222-4222-8222-222222222222';
const conversation = '33333333-3333-4333-8333-333333333333';

final class ConversationAuth implements HermesRelayAuthSession {
  /// Holds a token check open, like a network refresh, while a test acts.
  Future<void> Function()? beforeToken;

  /// Fails the next token check once, like a refresh lost in a network gap.
  bool failNextToken = false;
  @override
  Future<bool> ensureValidToken() async {
    final pause = beforeToken;
    beforeToken = null;
    await pause?.call();
    final valid = !failNextToken;
    failNextToken = false;
    return valid;
  }

  void Function()? onBearerRead;

  @override
  String? currentAccessToken() {
    final observed = onBearerRead;
    onBearerRead = null;
    observed?.call();
    return 'synthetic-token';
  }

  @override
  void verifyIdentity() {}
}

final class ConversationAdapter implements HttpClientAdapter {
  List<Map<String, Object?>>? parentDescriptors;
  int? parentTopologyRevision;
  Future<({int status, Map<String, Object?> body})> Function(
    RequestOptions options,
  )?
  patchReply;
  bool deleteReturnsActive = false;
  final requests = <RequestOptions>[];
  bool changeOnSecondPage = false;
  bool wrongConversation = false;
  bool sessionMode = false;
  bool gatewayListed = true;

  /// Session-mode gateways listed beside `gw-contract`; each one is served the
  /// same replies under its own id.
  final extraGateways = <String>{};

  /// Gateways whose session-mode channel reads fail on the network.
  final unreadableGateways = <String>{};

  /// Session-mode channel reads that fail on the network before one succeeds.
  int channelReadFailures = 0;

  /// Session-mode gateway list reads that fail on the network before one
  /// succeeds.
  int gatewayListFailures = 0;

  /// Holds the next session-mode gateway list read open once while a test acts.
  Future<void> Function()? beforeGatewayList;

  /// Runs before every session-mode device registration of this gateway.
  Future<void> Function(String gatewayId)? beforeRegistration;

  /// Refuses every session-mode device registration of these gateways with this
  /// synthetic relay reply, until a test removes the entry.
  final registrationRefusals =
      <String, ({int status, String body, String? retryAfter})>{};
  Future<void> Function()? beforeConversationList;
  Future<void> Function()? beforeEvents;
  Future<void> Function()? beforeDelete;
  String deleteResponse = 'ok';
  bool emptyRoot = false;
  bool rootExists = true;
  String? bootstrapError;
  void Function()? onBootstrap;
  bool promptMode = false;
  bool mediaMode = false;
  bool rejectMediaContext = false;

  /// Holds the next media context reply open once while a test acts.
  Future<void> Function()? beforeMediaContextReply;

  /// The filename the relay reports for an upload.
  String uploadFilename = 'Synthetic.png';

  /// Refuses the next `/actions` request once with this synthetic relay reply.
  ({int status, String body, String? retryAfter})? actionRefusal;

  /// Holds the next `POST /media` (type `upload`) or `/actions` request of
  /// this action type open once, after it is recorded in [requests].
  ({String type, Future<void> Function() pause})? beforeSend;
  int _acceptedActions = 0;
  Map<String, Object?>? uploadedIntent;
  String? uploadedActionId;

  /// Serves a later events page for the `after` cursor; null keeps the default.
  Map<String, Object?>? Function(String after)? laterEvents;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    var status = 200;
    late Map<String, Object?> body;
    final path = options.uri.path;
    final gatewayId = extraGateways.firstWhere(
      (id) => path.contains('/gateways/$id/'),
      orElse: () => 'gw-contract',
    );
    final send = beforeSend;
    if (send != null &&
        options.method == 'POST' &&
        (path.endsWith('/media') && send.type == 'upload' ||
            path.endsWith('/actions') &&
                (options.data as Map)['type'] == send.type)) {
      beforeSend = null;
      await send.pause();
    }
    if (sessionMode && path.endsWith('/gateways')) {
      final pause = beforeGatewayList;
      beforeGatewayList = null;
      await pause?.call();
      if (gatewayListFailures > 0) {
        gatewayListFailures--;
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        );
      }
      body = {
        'gateways': [
          for (final id in [if (gatewayListed) 'gw-contract', ...extraGateways])
            {
              'gatewayId': id,
              'state': 'active',
              'connected': true,
              'createdAt': 1700000000000,
              'channelCount': 1,
              'deviceCount': 1,
              'queuedMessageCount': 0,
              'undeliveredEventCount': 1,
              'undeliveredBytes': 1,
            },
        ],
      };
    } else if (sessionMode &&
        path.endsWith('/channels') &&
        options.method == 'POST') {
      expect(options.data, {'ensureUsableRoot': true});
      if (bootstrapError == 'rejected') {
        return ResponseBody.fromString(
          '{"error":"channel_quota_exceeded"}',
          409,
          headers: {
            'content-type': ['application/json'],
          },
        );
      }
      if (bootstrapError == 'lost_response') rootExists = true;
      if (bootstrapError == 'timeout' || bootstrapError == 'lost_response') {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      }
      rootExists = true;
      onBootstrap?.call();
      status = 201;
      body = {
        'gatewayId': 'gw-contract',
        'channelId': device,
        'displayName': 'Hermes',
        'archived': false,
        'home': true,
        'createdAt': 1700000000000,
      };
    } else if (sessionMode && path.endsWith('/channels')) {
      if (channelReadFailures > 0 || unreadableGateways.contains(gatewayId)) {
        if (channelReadFailures > 0) channelReadFailures--;
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
        );
      }
      body = {
        'channels': [
          {
            'gatewayId': 'gw-contract',
            'channelId': device,
            'displayName': 'Root',
            'archived': false,
            'home': true,
            'createdAt': 1700000000000,
          },
        ],
      };
    } else if (sessionMode && path.endsWith('/devices')) {
      await beforeRegistration?.call(gatewayId);
      if (registrationRefusals[gatewayId] case final refusal?) {
        return _refuse(refusal);
      }
      body = sample('device-registration');
    } else if (sessionMode && path.endsWith('/capability-profile')) {
      body = sample('capability-profile');
      if (promptMode) {
        (body['capabilities'] as List).add('interactive_prompts');
      }
      if (mediaMode) (body['capabilities'] as List).add('private_media');
      if (options.method == 'PUT') body['changed'] = false;
    } else if (path.endsWith('/protocol')) {
      body = sample('protocol');
      if (mediaMode) {
        (body['capabilities'] as List).add('private_media');
        (body['actions'] as List).add('send_media');
      }
      if (promptMode) {
        (body['capabilities'] as List).add('interactive_prompts');
        (body['actions'] as List).add('answer_prompt');
      }
    } else if (mediaMode && path.endsWith('/media-context')) {
      final pause = beforeMediaContextReply;
      beforeMediaContextReply = null;
      await pause?.call();
      status = rejectMediaContext ? 422 : 200;
      body = rejectMediaContext
          ? {'error': 'invalid_request'}
          : {
              'protocolVersion': 3,
              'type': 'media_context',
              'gatewayId': 'gw-contract',
              'accountGeneration': device,
              'gatewayGeneration': device,
              'deviceId': device,
              'deviceGeneration': generation,
              'capabilityRevision': 1,
            };
    } else if (mediaMode && path.endsWith('/media')) {
      await requestStream?.drain<void>();
      Object? header(String name) => options.headers.entries
          .firstWhere((e) => e.key.toLowerCase() == name.toLowerCase())
          .value;
      uploadedActionId = header('X-Media-Action-Id') as String;
      uploadedIntent = {
        'accountGeneration': device,
        'gatewayGeneration': device,
        'deviceId': device,
        'deviceGeneration': generation,
        'channelId': header('X-Hermes-Channel-Id'),
        'conversationId': header('X-Hermes-Conversation-Id'),
        'clientMessageId': header('X-Client-Message-Id'),
        'direction': 'app_to_hermes',
        'mediaKind': header('X-Media-Kind'),
        'mime': header('Content-Type'),
        'filename': uploadFilename,
        'size': 3,
        'declaredSha256': header('X-Media-Sha256'),
      };
      body = {
        'protocolVersion': 3,
        'type': 'media_action_status',
        'gatewayId': 'gw-contract',
        'mediaActionId': uploadedActionId,
        'mediaId': uploadedActionId,
        'state': 'ready',
        'uploadIntent': uploadedIntent,
        'sendIntent': null,
        'verifiedSha256': header('X-Media-Sha256'),
        'acceptedResult': null,
      };
    } else if (path.endsWith('/events')) {
      await beforeEvents?.call();
      body = sample(
        sessionMode && options.uri.queryParameters['after'] != '0'
            ? 'events-empty'
            : 'events-page',
      );
      if (sessionMode && options.uri.queryParameters['after'] != '0') {
        body['nextCursor'] = int.parse(options.uri.queryParameters['after']!);
      }
      if (promptMode && options.uri.queryParameters['after'] == '0') {
        body['events'] = [
          sample('durable-event-metadata-prompt')
            ..['direction'] = 'hermes_to_app',
        ];
      }
      body = laterEvents?.call(options.uri.queryParameters['after']!) ?? body;
    } else if (path.endsWith('/ack')) {
      body = sample('ack-result');
      if (laterEvents != null) {
        body['throughCursor'] = (options.data as Map)['throughCursor'];
      }
    } else if (path.endsWith('/conversations')) {
      await beforeConversationList?.call();
      if (options.uri.queryParameters['after'] == '2' && changeOnSecondPage) {
        changeOnSecondPage = false;
        status = 409;
        body = {'error': 'topology_changed'};
      } else {
        body = sample(
          options.uri.queryParameters['after'] == '2'
              ? 'conversation-list-last-page'
              : 'conversation-list-page',
        );
      }
    } else if (path.endsWith('/actions')) {
      if (actionRefusal case final refusal?) {
        actionRefusal = null;
        return _refuse(refusal);
      }
      body = sample(switch ((options.data as Map)['type']) {
        'answer_prompt' => 'prompt-answer-accepted',
        'stop_run' => 'stop-requested',
        _ => 'message-accepted',
      });
      if (sessionMode) {
        body['conversationId'] = (options.data as Map)['conversationId'];
        final action = options.data as Map;
        if (action['type'] == 'answer_prompt') {
          for (final key in [
            'answerId',
            'optionId',
            'promptId',
            'promptMessageId',
          ]) {
            body[key] = action[key];
          }
        } else {
          body['messageId'] = action['clientMessageId'];
        }
        // Each later acceptance is its own relay event.
        final n = _acceptedActions++;
        body['eventId'] =
            '44444444-4444-4444-8444-'
            '${(0x444444444444 + n).toRadixString(16)}';
        body['sequence'] = 2 + n;
      }
      if (wrongConversation) body['conversationId'] = generation;
    } else if (options.method == 'PATCH') {
      final reply = await patchReply?.call(options);
      status = reply?.status ?? 200;
      body = reply?.body ?? (sample('descriptor-thread')..['revision'] = 2);
    } else if (options.method == 'DELETE') {
      await beforeDelete?.call();
      if (deleteResponse == 'uncertain') {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      }
      if (deleteResponse == 'failed') {
        return ResponseBody.fromString(
          '{"error":"conversation_revision_conflict"}',
          409,
          headers: {
            'content-type': ['application/json'],
          },
        );
      }
      body = deleteReturnsActive
          ? (sample('descriptor-thread')..['revision'] = 2)
          : sample('descriptor-deleted');
    } else {
      throw StateError('Unexpected local fixture request');
    }
    if (parentDescriptors != null && path.endsWith('/conversations')) {
      if (parentTopologyRevision case final revision?) {
        body['topologyRevision'] = revision;
      }
      body['conversations'] = [
        ...(sample('conversation-list-page')['conversations'] as List).take(1),
        ...parentDescriptors!,
      ];
      body['nextAfter'] = null;
    }
    if (emptyRoot &&
        path.endsWith('/channels') &&
        options.method == 'GET' &&
        !rootExists) {
      body['channels'] = [];
    }
    if (emptyRoot && path.endsWith('/conversations')) {
      body['conversations'] = rootExists && bootstrapError != 'topology_missing'
          ? (sample('conversation-list-page')['conversations'] as List)
                .take(1)
                .toList()
          : [];
      body['nextAfter'] = null;
    }
    if (emptyRoot && path.endsWith('/events')) {
      body = sample('events-empty');
      body['nextCursor'] = 0;
    }
    final reply = jsonEncode(body);
    return ResponseBody.fromString(
      gatewayId == 'gw-contract'
          ? reply
          : reply.replaceAll('gw-contract', gatewayId),
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  ResponseBody _refuse(
    ({int status, String body, String? retryAfter}) refusal,
  ) => ResponseBody.fromString(
    refusal.body,
    refusal.status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
      if (refusal.retryAfter case final after?) 'retry-after': [after],
    },
  );

  @override
  void close({bool force = false}) {}
}

final class ConversationSockets implements HermesRelaySocketConnector {
  final connections = <ConversationSocket>[];
  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) {
    final socket = ConversationSocket();
    connections.add(socket);
    return socket;
  }
}

final class ConversationSocket implements HermesRelayLiveSocket {
  final controller = StreamController<Object?>(sync: true);
  @override
  Future<void> get ready async {}
  @override
  Stream<Object?> get frames => controller.stream;
  @override
  Future<void> close() => controller.close();
}

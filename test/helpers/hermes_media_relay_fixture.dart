// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';

/// Gateway, device and account id the synthetic relay reports.
const mediaRelayFixtureId = '11111111-1111-4111-8111-111111111111';

/// Asset version every [MediaVaultFixture] read lease reports.
const mediaVaultFixtureVersion = HermesMediaAssetVersion(
  '22222222-2222-4222-8222-222222222222',
  1,
);

/// SHA-256 of the 3-byte payload `[1, 2, 3]` that [MediaVaultFixture] serves.
final mediaVaultFixtureSha256 = sha256.convert([1, 2, 3]).toString();

/// Protocol descriptor [MediaRelayFixture] advertises by default.
final mediaRelayFixtureProtocol = HermesRelayProtocolDescriptor.fromJson(
  {
    'protocolVersion': 2,
    'capabilities': [
      'typed_text_actions',
      'typed_text_events',
      'history_gaps',
      'private_media',
      'reaction_snapshots',
    ],
    'actions': ['send_text', 'send_media'],
    'eventTypes': ['message_created', 'message_edited'],
  },
  acceptedCapabilities: {
    ...hermesRelaySupportedCapabilities,
    HermesRelayProtocolCapability.privateMedia,
  },
);

/// Id of synthetic channel [n] (0 to 3) that [MediaRelayFixture] lists.
String mediaRelayFixtureChannel(int n) =>
    '${n + 3}3333333-3333-4333-8333-333333333333';

const _id = mediaRelayFixtureId;
final _hash = mediaVaultFixtureSha256;

final class MediaRelayFixture
    implements
        HermesRelayTransport,
        HermesRelayVersionedTransport,
        HermesRelayRichTransport,
        HermesRelayMediaTransportOwner {
  String generation = _id;
  int revision = 1;
  int registrations = 0;
  int profileReads = 0;

  /// Thrown by the next profile read only.
  Object? nextProfileFailure;
  int textFailures = 0;
  final textErrors = <HermesRelayTransportException>[];
  Object? textFailure;
  Object? reachabilityFailure;

  /// Holds the next gateway list read only.
  ({Completer<void> entered, Completer<void> release})? nextGatewayListHold;
  Future<void> Function()? beforeListChannels;
  HermesRelayProtocolDescriptor protocol = mediaRelayFixtureProtocol;
  final textProfiles = <(String?, String?, int?)>[];
  final sockets = <_Socket>[];
  void failLive(Object error) => sockets.last._frames.addError(error);
  Completer<void>? registrationEntered;
  Completer<void>? registrationRelease;
  int ordinaryAcknowledgements = 0;
  final pageCursors = <int>[];
  void wake() => sockets.last._frames.add({'type': 'event', 'event': {}});
  void live(Map<String, Object?> frame) => sockets.last._frames.add(frame);
  final events = <Map<String, Object?>>[];
  final textSent = <HermesRelaySendTextAction>[];

  /// Each text call at transport entry, recorded before [beforeTextDispatch].
  final textEntered = <HermesRelaySendTextAction>[];
  Future<void> Function()? beforeTextDispatch;
  Future<void> Function()? beforeOpenRichLive;
  @override
  final MediaTransportFixture media = MediaTransportFixture();
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected relay call: ${invocation.memberName}');
  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) async => protocol;
  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    if (nextGatewayListHold case final hold?) {
      nextGatewayListHold = null;
      hold.entered.complete();
      await hold.release.future;
    }
    if (reachabilityFailure != null) throw reachabilityFailure!;
    return [const HermesRelayGateway(gatewayId: _id, active: true)];
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async {
    await beforeListChannels?.call();
    return [
      for (var n = 0; n < 4; n++)
        HermesRelayChannel(
          gatewayId: _id,
          channelId: mediaRelayFixtureChannel(n),
          displayName: 'Synthetic $n',
          archived: false,
        ),
    ];
  }

  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    registrations++;
    if (registrationEntered != null && !registrationEntered!.isCompleted) {
      registrationEntered!.complete();
    }
    await registrationRelease?.future;
    return HermesRelayVersionedDevice.fromJson({
      'protocolVersion': 2,
      'deviceId': deviceId,
      'createdAt': 1,
      'deviceGeneration': generation,
    });
  }

  @override
  Future<HermesRelayMessageAccepted> submitAction({
    required String gatewayId,
    String? deviceId,
    String? deviceGeneration,
    int? capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendTextAction action,
  }) async {
    textEntered.add(action);
    await beforeTextDispatch?.call();
    textSent.add(action);
    textProfiles.add((deviceId, deviceGeneration, capabilityRevision));
    if (textFailure != null) throw textFailure!;
    if (textErrors.isNotEmpty) {
      final error = textErrors.removeAt(0);
      if (error.code == HermesRelayErrorCode.staleCapabilityProfile) revision++;
      throw error;
    }
    if (textFailures > 0) {
      textFailures--;
      revision++;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.staleCapabilityProfile,
      );
    }
    return HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': gatewayId,
      'channelId': action.channelId,
      'messageId': action.clientMessageId,
      'bufferId': action.clientMessageId,
      'eventId': action.clientMessageId,
      'sequence': media.sent.length + textSent.length,
    });
  }

  @override
  Future<HermesRelayCapabilityProfile> getCapabilityProfile({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    profileReads++;
    if (nextProfileFailure case final failure?) {
      nextProfileFailure = null;
      throw failure;
    }
    return HermesRelayCapabilityProfile.fromJson(_profile());
  }

  @override
  Future<HermesRelayCapabilityProfileUpdate> putCapabilityProfile({
    required String gatewayId,
    required HermesRelayCapabilityProfileMutation mutation,
    required HermesRelayProtocolDescriptor protocol,
  }) async => HermesRelayCapabilityProfileUpdate.fromJson({
    ..._profile(),
    'changed': false,
  });
  Map<String, Object?> _profile() => {
    'protocolVersion': 2,
    'deviceId': _id,
    'deviceGeneration': generation,
    'capabilityRevision': revision,
    'capabilities': ['private_media', 'reaction_snapshots'],
  };
  @override
  Future<HermesRelayEventPageV2> pageRichEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required Set<HermesRelayProtocolCapability> effectiveCapabilities,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    pageCursors.add(afterCursor);
    final selected = events
        .where((event) => (event['sequence'] as int) > afterCursor)
        .take(limit)
        .toList();
    return HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': selected.isEmpty ? 'empty' : 'events',
        'deviceGeneration': deviceGeneration,
        'events': selected,
        'nextCursor': selected.isEmpty
            ? afterCursor
            : selected.last['sequence'],
      },
      expectedGatewayId: gatewayId,
      expectedDeviceGeneration: deviceGeneration,
      afterCursor: afterCursor,
      limit: limit,
      effectiveCapabilities: effectiveCapabilities,
    );
  }

  @override
  Future<HermesRelayAcknowledgementV2> acknowledgeV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int throughCursor,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    ordinaryAcknowledgements++;
    return HermesRelayAcknowledgementV2.fromJson(
      {
        'protocolVersion': 2,
        'deviceGeneration': deviceGeneration,
        'throughCursor': throughCursor,
      },
      expectedDeviceGeneration: deviceGeneration,
      expectedThroughCursor: throughCursor,
    );
  }

  @override
  Future<HermesRelayLiveSocket> openRichLive({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    await beforeOpenRichLive?.call();
    final socket = _Socket();
    sockets.add(socket);
    return socket;
  }

  @override
  Future<HermesRelayEventPageV2> pageEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) => pageRichEventsV2(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
    capabilityRevision: 0,
    effectiveCapabilities: {},
    afterCursor: afterCursor,
    limit: limit,
    protocol: protocol,
  );

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async => _Socket();
}

final class _Socket implements HermesRelayLiveSocket {
  final _frames = StreamController<Object?>();
  @override
  Stream<Object?> get frames => _frames.stream;
  @override
  Future<void> get ready async {}
  @override
  Future<void> close() async {
    await _frames.close();
  }
}

final class MediaTransportFixture implements HermesRelayMediaTransport {
  Future<void> Function(Stream<List<int>>)? consumeUpload;
  final downloads = <String>[];
  final acknowledgements = <List<Map<String, Object?>>>[];
  Future<Stream<List<int>>> Function(String eventId)? downloadSource;
  bool loseFirstAck = false;
  bool loseAckReplies = false;
  int activeDownloads = 0;
  int maximumDownloads = 0;
  @override
  Future<void> download(
    HermesRelayMediaRequest request, {
    required String mediaId,
    required String eventId,
    CancelToken? cancelToken,
    required Future<void> Function(Stream<List<int>>) consume,
  }) async {
    downloads.add(eventId);
    activeDownloads++;
    if (activeDownloads > maximumDownloads) maximumDownloads = activeDownloads;
    try {
      await consume(
        await downloadSource?.call(eventId) ?? Stream.value([1, 2, 3]),
      );
    } finally {
      activeDownloads--;
    }
  }

  @override
  Future<void> acknowledge(
    HermesRelayMediaRequest request, {
    required int throughCursor,
    required List<HermesMediaAcknowledgement> dispositions,
  }) async {
    acknowledgements.add(dispositions.map((d) => d.toJson()).toList());
    if (loseAckReplies || (loseFirstAck && acknowledgements.length == 1)) {
      throw const HermesRelayMediaHttpFailure(503);
    }
  }

  final uploads =
      <
        ({
          String action,
          HermesRelayMediaUploadIntent intent,
          Completer<HermesRelayMediaActionStatus> done,
        })
      >[];
  final sent = <HermesRelayMediaSendIntent>[];
  int cancellations = 0;
  Completer<void>? uploadStarted;
  Future<void> Function()? beforeUploadDispatch;
  bool rejectCancellation = false;
  HermesRelayMediaHttpFailure? cancelFailure;
  HermesRelayMediaHttpFailure? statusFailure;
  HermesRelayMediaHttpFailure? statusAdmissionFailure;
  final _absentActions = <String>{};
  bool holdOnStop = false;
  bool loseFirstSendReply = false;
  Completer<void>? sendRelease;
  Completer<void>? cancelRelease;
  int statusCalls = 0;
  Completer<String>? statusEntered;
  Completer<void>? statusRelease;
  HermesRelayMediaActionStatus Function()? statusOverride;
  int contextCalls = 0;
  Object? contextFailure;
  bool repeatContextFailure = false;
  HermesRelayMediaHttpFailure? sendFailure;
  void Function()? onAdmissionFailure;
  Completer<void>? contextRelease;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected media call: ${invocation.memberName}');
  void release(int n) {
    final upload = uploads[n];
    if (!upload.done.isCompleted) {
      _absentActions.remove(upload.action);
      upload.done.complete(
        HermesRelayMediaActionStatus.fromJson({
          'protocolVersion': 2,
          'type': 'media_action_status',
          'gatewayId': _id,
          'mediaActionId': upload.action,
          'mediaId': upload.action,
          'state': 'ready',
          'uploadIntent': upload.intent.json,
          'sendIntent': null,
          'verifiedSha256': _hash,
          'acceptedResult': null,
        }),
      );
    }
  }

  void failUpload(int n, Object failure) {
    final upload = uploads[n];
    _absentActions.add(upload.action);
    onAdmissionFailure?.call();
    upload.done.completeError(failure);
  }

  @override
  void requestStop({String? gatewayId}) {
    if (holdOnStop) return;
    for (final upload in uploads) {
      if (!upload.done.isCompleted) {
        upload.done.completeError(StateError('Synthetic stop'));
      }
    }
  }

  @override
  Future<HermesRelayMediaContext> context(
    HermesRelayMediaRequest request,
  ) async {
    contextCalls++;
    await contextRelease?.future;
    final failure = contextFailure;
    if (failure != null) {
      if (!repeatContextFailure) contextFailure = null;
      onAdmissionFailure?.call();
      throw failure;
    }
    return HermesRelayMediaContext.fromJson({
      'protocolVersion': 2,
      'type': 'media_context',
      'gatewayId': _id,
      'accountGeneration': _id,
      'gatewayGeneration': _id,
      'deviceId': _id,
      'deviceGeneration': request.deviceGeneration,
      'capabilityRevision': request.capabilityRevision,
    });
  }

  @override
  Future<HermesRelayMediaActionStatus> upload(
    HermesRelayMediaRequest request, {
    required String actionId,
    required HermesRelayMediaUploadIntent intent,
    required HermesMediaReadLease source,
    Future<void> Function()? beforeDispatch,
  }) async {
    await beforeUploadDispatch?.call();
    await beforeDispatch?.call();
    if (consumeUpload != null) {
      await consumeUpload!(source.plaintext);
    } else {
      await source.plaintext.drain<void>();
    }
    final done = Completer<HermesRelayMediaActionStatus>();
    uploads.add((action: actionId, intent: intent, done: done));
    uploadStarted?.complete();
    return done.future;
  }

  @override
  Future<HermesRelayMessageAccepted> send(
    HermesRelayMediaRequest request,
    HermesRelayMediaSendIntent intent, {
    Future<void> Function()? beforeDispatch,
  }) async {
    await beforeDispatch?.call();
    final failure = sendFailure;
    if (failure != null) {
      sendFailure = null;
      onAdmissionFailure?.call();
      throw failure;
    }
    sent.add(intent);
    await sendRelease?.future;
    if (loseFirstSendReply) {
      loseFirstSendReply = false;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
    return HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': _id,
      'channelId': intent.json['channelId'],
      'messageId': intent.json['clientMessageId'],
      'bufferId': intent.json['mediaId'],
      'eventId': intent.json['mediaId'],
      'sequence': sent.length,
    });
  }

  @override
  Future<HermesRelayMediaActionStatus> status(
    HermesRelayMediaRequest request,
    String actionId,
  ) async {
    statusCalls++;
    if (statusEntered case final entered? when !entered.isCompleted) {
      entered.complete(actionId);
    }
    await statusRelease?.future;
    final override = statusOverride;
    if (override != null) {
      statusOverride = null;
      return override();
    }
    final admissionFailure = statusAdmissionFailure;
    if (admissionFailure != null) {
      statusAdmissionFailure = null;
      onAdmissionFailure?.call();
      throw admissionFailure;
    }
    final failure = statusFailure;
    if (failure != null) throw failure;
    if (_absentActions.contains(actionId) ||
        !uploads.any((upload) => upload.action == actionId)) {
      throw const HermesRelayMediaHttpFailure(404);
    }
    final upload = uploads.lastWhere((u) => u.action == actionId);
    final matching = sent
        .where((s) => s.json['mediaActionId'] == actionId)
        .toList();
    final send = matching.isEmpty ? null : matching.single;
    return HermesRelayMediaActionStatus.fromJson({
      'protocolVersion': 2,
      'type': 'media_action_status',
      'gatewayId': _id,
      'mediaActionId': actionId,
      'mediaId': actionId,
      'state': send == null ? 'ready' : 'committed',
      'uploadIntent': upload.intent.json,
      'sendIntent': send?.json,
      'verifiedSha256': _hash,
      'acceptedResult': send == null
          ? null
          : {
              'protocolVersion': 2,
              'type': 'message_accepted',
              'gatewayId': _id,
              'channelId': send.json['channelId'],
              'messageId': send.json['clientMessageId'],
              'bufferId': actionId,
              'eventId': actionId,
              'sequence': sent.indexOf(send) + 1,
            },
    });
  }

  @override
  Future<bool> cancel(HermesRelayMediaRequest request, String actionId) async {
    cancellations++;
    if (rejectCancellation) throw const HermesRelayMediaHttpFailure(401);
    final failure = cancelFailure;
    if (failure != null) throw failure;
    await cancelRelease?.future;
    if (sent.any((intent) => intent.json['mediaActionId'] == actionId)) {
      throw const HermesRelayMediaHttpFailure(409);
    }
    return true;
  }
}

/// Media vault whose reads serve `[1, 2, 3]` as [mediaVaultFixtureVersion].
///
/// [open] counts read leases opened and not yet closed.
final class MediaVaultFixture implements HermesMediaVaultPort {
  int open = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault call: ${invocation.memberName}');
  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async {
    open++;
    return _Lease(this);
  }
}

final class _Lease implements HermesMediaReadLease {
  _Lease(this.vault);
  final MediaVaultFixture vault;
  bool closed = false;
  @override
  HermesMediaAssetVersion get version => mediaVaultFixtureVersion;
  @override
  int get size => 3;
  @override
  String get sha256 => _hash;
  @override
  Stream<List<int>> get plaintext => Stream.fromIterable([
    [1],
    [2, 3],
  ]);
  @override
  void requestCancel() {}
  @override
  Future<void> get settled async {}
  @override
  Future<void> close() async {
    if (!closed) {
      closed = true;
      vault.open--;
    }
  }
}

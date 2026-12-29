// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'hermes_relay_wire.dart';

const hermesConversationThreadsCapability = 'conversation_threads';
const hermesMaximumLiveConversations = 256;
const hermesMaximumKnownConversationIdentities = 4096;
const hermesMaximumConversationMissedCountRows = 3200;
const hermesMaximumConversationTitleScalars = 120;
const hermesConversationRelayMigration = 19;
const hermesConversationDriftSchema = 67;

/// Immutable, strictly checked JSON value; absent optional keys stay absent.
base class HermesRelayV3Object {
  HermesRelayV3Object._(String contract, Map<String, Object?> json)
    : _json = _checked(contract, json);
  final Map<String, Object?> _json;
  Map<String, Object?> toJson() => _copy(_json) as Map<String, Object?>;
}

/// Frozen v3 ConversationAddress; parsing performs no I/O.
final class HermesRelayV3ConversationAddress extends HermesRelayV3Object {
  factory HermesRelayV3ConversationAddress({
    required String channelId,
    required String conversationId,
  }) => HermesRelayV3ConversationAddress.fromJson({
    'channelId': channelId,
    'conversationId': conversationId,
  });
  HermesRelayV3ConversationAddress.fromJson(Map<String, Object?> json)
    : super._('ConversationAddress', json);
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
}

/// Frozen v3 ConversationDescriptor; parsing performs no I/O.
final class HermesRelayV3ConversationDescriptor extends HermesRelayV3Object {
  factory HermesRelayV3ConversationDescriptor({
    required String channelId,
    required String conversationId,
    required String gatewayId,
    required String? threadId,
    required String? legacyChannelId,
    required String? parentConversationId,
    required String? title,
    required String origin,
    required String? jobId,
    required String lifecycle,
    required int createdAt,
    required int updatedAt,
    required int revision,
  }) => HermesRelayV3ConversationDescriptor.fromJson({
    'channelId': channelId,
    'conversationId': conversationId,
    'gatewayId': gatewayId,
    'threadId': threadId,
    'legacyChannelId': legacyChannelId,
    'parentConversationId': parentConversationId,
    'title': title,
    'origin': origin,
    'jobId': jobId,
    'lifecycle': lifecycle,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'revision': revision,
  });
  HermesRelayV3ConversationDescriptor.fromJson(Map<String, Object?> json)
    : super._('ConversationDescriptor', json);
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get gatewayId => _json['gatewayId'] as String;
  String? get threadId =>
      _json['threadId'] == null ? null : _json['threadId'] as String;
  String? get legacyChannelId => _json['legacyChannelId'] == null
      ? null
      : _json['legacyChannelId'] as String;
  String? get parentConversationId => _json['parentConversationId'] == null
      ? null
      : _json['parentConversationId'] as String;
  String? get title => _json['title'] == null ? null : _json['title'] as String;
  String get origin => _json['origin'] as String;
  String? get jobId => _json['jobId'] == null ? null : _json['jobId'] as String;
  String get lifecycle => _json['lifecycle'] as String;
  int get createdAt => _json['createdAt'] as int;
  int get updatedAt => _json['updatedAt'] as int;
  int get revision => _json['revision'] as int;
}

/// Frozen v3 SendTextAction; parsing performs no I/O.
final class HermesRelayV3SendTextAction extends HermesRelayV3Object {
  factory HermesRelayV3SendTextAction({
    required String channelId,
    required String conversationId,
    required String clientMessageId,
    required String text,
  }) => HermesRelayV3SendTextAction.fromJson({
    'type': 'send_text',
    'channelId': channelId,
    'conversationId': conversationId,
    'clientMessageId': clientMessageId,
    'text': text,
  });
  HermesRelayV3SendTextAction.fromJson(Map<String, Object?> json)
    : super._('SendTextAction', json);
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get clientMessageId => _json['clientMessageId'] as String;
  String get text => _json['text'] as String;
}

/// Frozen v3 SendReplyAction; parsing performs no I/O.
final class HermesRelayV3SendReplyAction extends HermesRelayV3Object {
  factory HermesRelayV3SendReplyAction({
    required String channelId,
    required String conversationId,
    required String clientMessageId,
    required String text,
    required String replyToMessageId,
  }) => HermesRelayV3SendReplyAction.fromJson({
    'type': 'send_reply',
    'channelId': channelId,
    'conversationId': conversationId,
    'clientMessageId': clientMessageId,
    'text': text,
    'replyToMessageId': replyToMessageId,
  });
  HermesRelayV3SendReplyAction.fromJson(Map<String, Object?> json)
    : super._('SendReplyAction', json);
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get clientMessageId => _json['clientMessageId'] as String;
  String get text => _json['text'] as String;
  String get replyToMessageId => _json['replyToMessageId'] as String;
}

/// Frozen v3 SendMediaAction; parsing performs no I/O.
final class HermesRelayV3SendMediaAction extends HermesRelayV3Object {
  factory HermesRelayV3SendMediaAction({
    required String channelId,
    required String conversationId,
    required String clientMessageId,
    required String mediaActionId,
    required String mediaId,
    required String mediaKind,
    required String caption,
    String? replyToMessageId,
  }) => HermesRelayV3SendMediaAction.fromJson({
    'type': 'send_media',
    'channelId': channelId,
    'conversationId': conversationId,
    'clientMessageId': clientMessageId,
    'mediaActionId': mediaActionId,
    'mediaId': mediaId,
    'mediaKind': mediaKind,
    'caption': caption,
    'replyToMessageId': ?replyToMessageId,
  });
  HermesRelayV3SendMediaAction.fromJson(Map<String, Object?> json)
    : super._('SendMediaAction', json);
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get clientMessageId => _json['clientMessageId'] as String;
  String get mediaActionId => _json['mediaActionId'] as String;
  String get mediaId => _json['mediaId'] as String;
  String get mediaKind => _json['mediaKind'] as String;
  String get caption => _json['caption'] as String;
  String? get replyToMessageId => _json['replyToMessageId'] == null
      ? null
      : _json['replyToMessageId'] as String;
}

/// Frozen v3 StopRunAction; parsing performs no I/O.
final class HermesRelayV3StopRunAction extends HermesRelayV3Object {
  factory HermesRelayV3StopRunAction({
    required String channelId,
    required String conversationId,
    required String clientActionId,
  }) => HermesRelayV3StopRunAction.fromJson({
    'type': 'stop_run',
    'channelId': channelId,
    'conversationId': conversationId,
    'clientActionId': clientActionId,
  });
  HermesRelayV3StopRunAction.fromJson(Map<String, Object?> json)
    : super._('StopRunAction', json);
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get clientActionId => _json['clientActionId'] as String;
}

/// Frozen v3 AnswerPromptAction; parsing performs no I/O.
final class HermesRelayV3AnswerPromptAction extends HermesRelayV3Object {
  factory HermesRelayV3AnswerPromptAction({
    required String channelId,
    required String conversationId,
    required String answerId,
    required String promptMessageId,
    required String promptId,
    required String optionId,
  }) => HermesRelayV3AnswerPromptAction.fromJson({
    'type': 'answer_prompt',
    'channelId': channelId,
    'conversationId': conversationId,
    'answerId': answerId,
    'promptMessageId': promptMessageId,
    'promptId': promptId,
    'optionId': optionId,
  });
  HermesRelayV3AnswerPromptAction.fromJson(Map<String, Object?> json)
    : super._('AnswerPromptAction', json);
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get answerId => _json['answerId'] as String;
  String get promptMessageId => _json['promptMessageId'] as String;
  String get promptId => _json['promptId'] as String;
  String get optionId => _json['optionId'] as String;
}

/// Frozen v3 MessageAccepted; parsing performs no I/O.
final class HermesRelayV3MessageAccepted extends HermesRelayV3Object {
  HermesRelayV3MessageAccepted.fromJson(Map<String, Object?> json)
    : super._('MessageAccepted', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get gatewayId => _json['gatewayId'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get type => _json['type'] as String;
  String get messageId => _json['messageId'] as String;
  String get bufferId => _json['bufferId'] as String;
  String get eventId => _json['eventId'] as String;
  int get sequence => _json['sequence'] as int;
}

/// Frozen v3 PromptAnswerAccepted; parsing performs no I/O.
final class HermesRelayV3PromptAnswerAccepted extends HermesRelayV3Object {
  HermesRelayV3PromptAnswerAccepted.fromJson(Map<String, Object?> json)
    : super._('PromptAnswerAccepted', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get gatewayId => _json['gatewayId'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get type => _json['type'] as String;
  String get promptMessageId => _json['promptMessageId'] as String;
  String get promptId => _json['promptId'] as String;
  String get answerId => _json['answerId'] as String;
  String get optionId => _json['optionId'] as String;
  String get state => _json['state'] as String;
  String get bufferId => _json['bufferId'] as String;
  String get eventId => _json['eventId'] as String;
  int get sequence => _json['sequence'] as int;
}

/// Frozen v3 StopRequested; parsing performs no I/O.
final class HermesRelayV3StopRequested extends HermesRelayV3Object {
  HermesRelayV3StopRequested.fromJson(Map<String, Object?> json)
    : super._('StopRequested', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get gatewayId => _json['gatewayId'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get type => _json['type'] as String;
  String get clientActionId => _json['clientActionId'] as String;
  String get state => _json['state'] as String;
}

/// Frozen v3 PatchConversationRequest; parsing performs no I/O.
final class HermesRelayV3PatchConversationRequest extends HermesRelayV3Object {
  factory HermesRelayV3PatchConversationRequest({
    required String channelId,
    required String clientActionId,
    required int expectedRevision,
    required String? title,
  }) => HermesRelayV3PatchConversationRequest.fromJson({
    'channelId': channelId,
    'clientActionId': clientActionId,
    'expectedRevision': expectedRevision,
    'title': title,
  });
  HermesRelayV3PatchConversationRequest.fromJson(Map<String, Object?> json)
    : super._('PatchConversationRequest', json);
  String get channelId => _json['channelId'] as String;
  String get clientActionId => _json['clientActionId'] as String;
  int get expectedRevision => _json['expectedRevision'] as int;
  String? get title => _json['title'] == null ? null : _json['title'] as String;
}

/// Frozen v3 DeleteConversationRequest; parsing performs no I/O.
final class HermesRelayV3DeleteConversationRequest extends HermesRelayV3Object {
  factory HermesRelayV3DeleteConversationRequest({
    required String channelId,
    required String clientActionId,
    required int expectedRevision,
  }) => HermesRelayV3DeleteConversationRequest.fromJson({
    'channelId': channelId,
    'clientActionId': clientActionId,
    'expectedRevision': expectedRevision,
  });
  HermesRelayV3DeleteConversationRequest.fromJson(Map<String, Object?> json)
    : super._('DeleteConversationRequest', json);
  String get channelId => _json['channelId'] as String;
  String get clientActionId => _json['clientActionId'] as String;
  int get expectedRevision => _json['expectedRevision'] as int;
}

/// Frozen v3 ConversationListPage; parsing performs no I/O.
final class HermesRelayV3ConversationListPage extends HermesRelayV3Object {
  HermesRelayV3ConversationListPage.fromJson(Map<String, Object?> json)
    : super._('ConversationListPage', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get deviceGeneration => _json['deviceGeneration'] as String;
  int get capabilityRevision => _json['capabilityRevision'] as int;
  int get topologyRevision => _json['topologyRevision'] as int;
  List<HermesRelayV3ConversationDescriptor> get conversations =>
      List.unmodifiable(
        (_json['conversations'] as List)
            .map(
              (v) => HermesRelayV3ConversationDescriptor.fromJson(
                Map<String, Object?>.from(v as Map),
              ),
            )
            .toList(growable: false),
      );
  int? get nextAfter =>
      _json['nextAfter'] == null ? null : _json['nextAfter'] as int;
}

/// Frozen v3 MissedConversationCount; parsing performs no I/O.
final class HermesRelayV3MissedConversationCount extends HermesRelayV3Object {
  HermesRelayV3MissedConversationCount.fromJson(Map<String, Object?> json)
    : super._('MissedConversationCount', json);
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  int get messageCount => _json['messageCount'] as int;
}

/// Frozen v3 HistoryGap; parsing performs no I/O.
final class HermesRelayV3HistoryGap extends HermesRelayV3Object {
  HermesRelayV3HistoryGap.fromJson(Map<String, Object?> json)
    : super._('HistoryGap', json);
  int get fromExclusive => _json['fromExclusive'] as int;
  int get throughCursor => _json['throughCursor'] as int;
  String get reason => _json['reason'] as String;
  bool get countsComplete => _json['countsComplete'] as bool;
  List<HermesRelayV3MissedConversationCount>? get missed =>
      _json['missed'] == null
      ? null
      : List.unmodifiable(
          (_json['missed'] as List)
              .map(
                (v) => HermesRelayV3MissedConversationCount.fromJson(
                  Map<String, Object?>.from(v as Map),
                ),
              )
              .toList(growable: false),
        );
}

/// Frozen v3 DurableEvent; parsing performs no I/O.
final class HermesRelayV3DurableEvent extends HermesRelayV3Object {
  HermesRelayV3DurableEvent.fromJson(Map<String, Object?> json)
    : super._('DurableEvent', json);
  String get eventId => _json['eventId'] as String;
  int get sequence => _json['sequence'] as int;
  int get createdAt => _json['createdAt'] as int;
  String get type => _json['type'] as String;
  String get gatewayId => _json['gatewayId'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get messageId => _json['messageId'] as String;
  String get direction => _json['direction'] as String;
  String get content => _json['content'] as String;
  Map<String, Object?> get metadata =>
      _json['metadata'] as Map<String, Object?>;
  HermesRelayV3ConversationDescriptor get conversation =>
      HermesRelayV3ConversationDescriptor.fromJson(
        _json['conversation'] as Map<String, Object?>,
      );
}

/// Frozen v3 EventPage; parsing performs no I/O.
final class HermesRelayV3EventPage extends HermesRelayV3Object {
  HermesRelayV3EventPage.fromJson(Map<String, Object?> json)
    : super._('EventPage', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get kind => _json['kind'] as String;
  String get deviceGeneration => _json['deviceGeneration'] as String;
  List<HermesRelayV3DurableEvent> get events => List.unmodifiable(
    (_json['events'] as List)
        .map(
          (v) => HermesRelayV3DurableEvent.fromJson(
            Map<String, Object?>.from(v as Map),
          ),
        )
        .toList(growable: false),
  );
  HermesRelayV3HistoryGap? get gap => _json['gap'] == null
      ? null
      : HermesRelayV3HistoryGap.fromJson(_json['gap'] as Map<String, Object?>);
  int get nextCursor => _json['nextCursor'] as int;
}

/// Frozen v3 AckRequest; parsing performs no I/O.
final class HermesRelayV3AckRequest extends HermesRelayV3Object {
  HermesRelayV3AckRequest.fromJson(Map<String, Object?> json)
    : super._('AckRequest', json);
  int get throughCursor => _json['throughCursor'] as int;
  List<Map<String, Object?>>? get mediaDispositions =>
      _json['mediaDispositions'] == null
      ? null
      : List.unmodifiable(
          (_json['mediaDispositions'] as List).cast<Map<String, Object?>>(),
        );
}

/// Frozen v3 AckResult; parsing performs no I/O.
final class HermesRelayV3AckResult extends HermesRelayV3Object {
  HermesRelayV3AckResult.fromJson(Map<String, Object?> json)
    : super._('AckResult', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get deviceGeneration => _json['deviceGeneration'] as String;
  int get throughCursor => _json['throughCursor'] as int;
  List<HermesRelayV3MediaDisposition>? get mediaDispositions =>
      _json['mediaDispositions'] == null
      ? null
      : List.unmodifiable(
          (_json['mediaDispositions'] as List)
              .map(
                (v) => HermesRelayV3MediaDisposition.fromJson(
                  Map<String, Object?>.from(v as Map),
                ),
              )
              .toList(growable: false),
        );
}

/// Frozen v3 MediaDisposition; parsing performs no I/O.
final class HermesRelayV3MediaDisposition extends HermesRelayV3Object {
  HermesRelayV3MediaDisposition.fromJson(Map<String, Object?> json)
    : super._('MediaDisposition', json);
  String get eventId => _json['eventId'] as String;
  String get mediaId => _json['mediaId'] as String;
  String get disposition => _json['disposition'] as String;
}

/// Frozen v3 MediaUploadIntent; parsing performs no I/O.
final class HermesRelayV3MediaUploadIntent extends HermesRelayV3Object {
  HermesRelayV3MediaUploadIntent.fromJson(Map<String, Object?> json)
    : super._('MediaUploadIntent', json);
  String get accountGeneration => _json['accountGeneration'] as String;
  String get gatewayGeneration => _json['gatewayGeneration'] as String;
  String get deviceId => _json['deviceId'] as String;
  String get deviceGeneration => _json['deviceGeneration'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get clientMessageId => _json['clientMessageId'] as String;
  String get direction => _json['direction'] as String;
  String get mediaKind => _json['mediaKind'] as String;
  String get mime => _json['mime'] as String;
  String get filename => _json['filename'] as String;
  int get size => _json['size'] as int;
  String get declaredSha256 => _json['declaredSha256'] as String;
}

/// Frozen v3 MediaActionStatus; parsing performs no I/O.
final class HermesRelayV3MediaActionStatus extends HermesRelayV3Object {
  HermesRelayV3MediaActionStatus.fromJson(Map<String, Object?> json)
    : super._('MediaActionStatus', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get type => _json['type'] as String;
  String get gatewayId => _json['gatewayId'] as String;
  String get mediaActionId => _json['mediaActionId'] as String;
  String? get mediaId =>
      _json['mediaId'] == null ? null : _json['mediaId'] as String;
  String get state => _json['state'] as String;
  HermesRelayV3MediaUploadIntent? get uploadIntent =>
      _json['uploadIntent'] == null
      ? null
      : HermesRelayV3MediaUploadIntent.fromJson(
          _json['uploadIntent'] as Map<String, Object?>,
        );
  HermesRelayV3SendMediaAction? get sendIntent => _json['sendIntent'] == null
      ? null
      : HermesRelayV3SendMediaAction.fromJson(
          _json['sendIntent'] as Map<String, Object?>,
        );
  String? get verifiedSha256 => _json['verifiedSha256'] == null
      ? null
      : _json['verifiedSha256'] as String;
  HermesRelayV3MessageAccepted? get acceptedResult =>
      _json['acceptedResult'] == null
      ? null
      : HermesRelayV3MessageAccepted.fromJson(
          _json['acceptedResult'] as Map<String, Object?>,
        );
}

/// Frozen v3 TransientStatus; parsing performs no I/O.
final class HermesRelayV3TransientStatus extends HermesRelayV3Object {
  HermesRelayV3TransientStatus.fromJson(Map<String, Object?> json)
    : super._('TransientStatus', json);
  int get version => _json['version'] as int;
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
  String get status => _json['status'] as String;
  int get expiresAt => _json['expiresAt'] as int;
  String? get turnId => _json['turnId'] as String?;
}

/// Frozen v3 TransientStatusClear; parsing performs no I/O.
final class HermesRelayV3TransientStatusClear extends HermesRelayV3Object {
  HermesRelayV3TransientStatusClear.fromJson(Map<String, Object?> json)
    : super._('TransientStatusClear', json);
  int get version => _json['version'] as int;
  String get type => _json['type'] as String;
  String get channelId => _json['channelId'] as String;
  String get conversationId => _json['conversationId'] as String;
}

/// Frozen v3 TransientStatusReset; parsing performs no I/O.
final class HermesRelayV3TransientStatusReset extends HermesRelayV3Object {
  HermesRelayV3TransientStatusReset.fromJson(Map<String, Object?> json)
    : super._('TransientStatusReset', json);
  int get version => _json['version'] as int;
  String get type => _json['type'] as String;
}

/// Frozen v3 TopologyChanged; parsing performs no I/O.
final class HermesRelayV3TopologyChanged extends HermesRelayV3Object {
  HermesRelayV3TopologyChanged.fromJson(Map<String, Object?> json)
    : super._('TopologyChanged', json);
  int get version => _json['version'] as int;
  String get type => _json['type'] as String;
  int get topologyRevision => _json['topologyRevision'] as int;
}

/// Frozen v3 LiveFrame; parsing performs no I/O.
final class HermesRelayV3LiveFrame extends HermesRelayV3Object {
  HermesRelayV3LiveFrame.fromJson(Map<String, Object?> json)
    : super._('LiveFrame', json);
  String get type => _json['type'] as String;
  Map<String, Object?> get event => _json['event'] as Map<String, Object?>;
}

/// Frozen v3 DurableFrame; parsing performs no I/O.
final class HermesRelayV3DurableFrame extends HermesRelayV3Object {
  HermesRelayV3DurableFrame.fromJson(Map<String, Object?> json)
    : super._('DurableFrame', json);
  String get type => _json['type'] as String;
  HermesRelayV3DurableEvent get event => HermesRelayV3DurableEvent.fromJson(
    _json['event'] as Map<String, Object?>,
  );
}

/// Frozen v3 DeviceRegistrationRequest; parsing performs no I/O.
final class HermesRelayV3DeviceRegistrationRequest extends HermesRelayV3Object {
  HermesRelayV3DeviceRegistrationRequest.fromJson(Map<String, Object?> json)
    : super._('DeviceRegistrationRequest', json);
  String get deviceId => _json['deviceId'] as String;
}

/// Frozen v3 DeviceRegistration; parsing performs no I/O.
final class HermesRelayV3DeviceRegistration extends HermesRelayV3Object {
  HermesRelayV3DeviceRegistration.fromJson(Map<String, Object?> json)
    : super._('DeviceRegistration', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get deviceId => _json['deviceId'] as String;
  int get createdAt => _json['createdAt'] as int;
  String get deviceGeneration => _json['deviceGeneration'] as String;
}

/// Frozen v3 CapabilityProfileRequest; parsing performs no I/O.
final class HermesRelayV3CapabilityProfileRequest extends HermesRelayV3Object {
  HermesRelayV3CapabilityProfileRequest.fromJson(Map<String, Object?> json)
    : super._('CapabilityProfileRequest', json);
  String get deviceGeneration => _json['deviceGeneration'] as String;
  int get expectedRevision => _json['expectedRevision'] as int;
  List<String> get capabilities =>
      List.unmodifiable((_json['capabilities'] as List).cast<String>());
}

/// Frozen v3 CapabilityProfile; parsing performs no I/O.
final class HermesRelayV3CapabilityProfile extends HermesRelayV3Object {
  HermesRelayV3CapabilityProfile.fromJson(Map<String, Object?> json)
    : super._('CapabilityProfile', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  String get deviceId => _json['deviceId'] as String;
  String get deviceGeneration => _json['deviceGeneration'] as String;
  int get capabilityRevision => _json['capabilityRevision'] as int;
  List<String> get capabilities =>
      List.unmodifiable((_json['capabilities'] as List).cast<String>());
  bool? get changed =>
      _json['changed'] == null ? null : _json['changed'] as bool;
}

/// Frozen v3 ProtocolDescriptor; parsing performs no I/O.
final class HermesRelayV3ProtocolDescriptor extends HermesRelayV3Object {
  HermesRelayV3ProtocolDescriptor.fromJson(Map<String, Object?> json)
    : super._('ProtocolDescriptor', json);
  int get protocolVersion => _json['protocolVersion'] as int;
  List<String> get capabilities =>
      List.unmodifiable((_json['capabilities'] as List).cast<String>());
  List<String> get actions =>
      List.unmodifiable((_json['actions'] as List).cast<String>());
  List<String> get eventTypes =>
      List.unmodifiable((_json['eventTypes'] as List).cast<String>());
}

/// Parses a named fixture shape without changing any running protocol client.
HermesRelayV3Object parseHermesRelayV3Contract(
  String contract,
  Map<String, Object?> json,
) => switch (contract) {
  'ConversationAddress' => HermesRelayV3ConversationAddress.fromJson(json),
  'ConversationDescriptor' => HermesRelayV3ConversationDescriptor.fromJson(
    json,
  ),
  'SendTextAction' => HermesRelayV3SendTextAction.fromJson(json),
  'SendReplyAction' => HermesRelayV3SendReplyAction.fromJson(json),
  'SendMediaAction' => HermesRelayV3SendMediaAction.fromJson(json),
  'StopRunAction' => HermesRelayV3StopRunAction.fromJson(json),
  'AnswerPromptAction' => HermesRelayV3AnswerPromptAction.fromJson(json),
  'MessageAccepted' => HermesRelayV3MessageAccepted.fromJson(json),
  'PromptAnswerAccepted' => HermesRelayV3PromptAnswerAccepted.fromJson(json),
  'StopRequested' => HermesRelayV3StopRequested.fromJson(json),
  'PatchConversationRequest' => HermesRelayV3PatchConversationRequest.fromJson(
    json,
  ),
  'DeleteConversationRequest' =>
    HermesRelayV3DeleteConversationRequest.fromJson(json),
  'ConversationListPage' => HermesRelayV3ConversationListPage.fromJson(json),
  'MissedConversationCount' => HermesRelayV3MissedConversationCount.fromJson(
    json,
  ),
  'HistoryGap' => HermesRelayV3HistoryGap.fromJson(json),
  'DurableEvent' => HermesRelayV3DurableEvent.fromJson(json),
  'EventPage' => HermesRelayV3EventPage.fromJson(json),
  'AckRequest' => HermesRelayV3AckRequest.fromJson(json),
  'AckResult' => HermesRelayV3AckResult.fromJson(json),
  'MediaDisposition' => HermesRelayV3MediaDisposition.fromJson(json),
  'MediaUploadIntent' => HermesRelayV3MediaUploadIntent.fromJson(json),
  'MediaActionStatus' => HermesRelayV3MediaActionStatus.fromJson(json),
  'TransientStatus' => HermesRelayV3TransientStatus.fromJson(json),
  'TransientStatusClear' => HermesRelayV3TransientStatusClear.fromJson(json),
  'TransientStatusReset' => HermesRelayV3TransientStatusReset.fromJson(json),
  'TopologyChanged' => HermesRelayV3TopologyChanged.fromJson(json),
  'LiveFrame' => HermesRelayV3LiveFrame.fromJson(json),
  'DurableFrame' => HermesRelayV3DurableFrame.fromJson(json),
  'DeviceRegistrationRequest' =>
    HermesRelayV3DeviceRegistrationRequest.fromJson(json),
  'DeviceRegistration' => HermesRelayV3DeviceRegistration.fromJson(json),
  'CapabilityProfileRequest' => HermesRelayV3CapabilityProfileRequest.fromJson(
    json,
  ),
  'CapabilityProfile' => HermesRelayV3CapabilityProfile.fromJson(json),
  'ProtocolDescriptor' => HermesRelayV3ProtocolDescriptor.fromJson(json),
  _ => HermesRelayV3Object._(contract, json),
};

const _schemas = <String, String>{
  'ConversationAddress': 'channelId:uuid conversationId:uuid',
  'ConversationDescriptor':
      'channelId:uuid conversationId:uuid gatewayId:gateway threadId:uuid? legacyChannelId:uuid? parentConversationId:uuid? title:title? origin:=legacy|user|agent_thread|cron jobId:id? lifecycle:=active|deleted createdAt:uint updatedAt:uint revision:positive',
  'SendTextAction':
      'type:=send_text channelId:uuid conversationId:uuid clientMessageId:uuid text:text',
  'SendReplyAction':
      'type:=send_reply channelId:uuid conversationId:uuid clientMessageId:uuid text:text replyToMessageId:id',
  'SendMediaAction':
      'type:=send_media channelId:uuid conversationId:uuid clientMessageId:uuid mediaActionId:uuid mediaId:uuid mediaKind:kind caption:caption replyToMessageId~:id',
  'StopRunAction':
      'type:=stop_run channelId:uuid conversationId:uuid clientActionId:uuid',
  'AnswerPromptAction':
      'type:=answer_prompt channelId:uuid conversationId:uuid answerId:uuid promptMessageId:id promptId:promptId optionId:optionId',
  'MessageAccepted':
      'protocolVersion:#3 gatewayId:gateway channelId:uuid conversationId:uuid type:=message_accepted messageId:id bufferId:uuid eventId:uuid sequence:positive',
  'PromptAnswerAccepted':
      'protocolVersion:#3 gatewayId:gateway channelId:uuid conversationId:uuid type:=prompt_answer_accepted promptMessageId:id promptId:promptId answerId:uuid optionId:optionId state:=submitted bufferId:uuid eventId:uuid sequence:positive',
  'StopRequested':
      'protocolVersion:#3 gatewayId:gateway channelId:uuid conversationId:uuid type:=stop_requested clientActionId:uuid state:=requested',
  'PatchConversationRequest':
      'channelId:uuid clientActionId:uuid expectedRevision:positive title:title?',
  'DeleteConversationRequest':
      'channelId:uuid clientActionId:uuid expectedRevision:positive',
  'ConversationListPage':
      'protocolVersion:#3 deviceGeneration:uuid capabilityRevision:uint topologyRevision:uint conversations:[ConversationDescriptor] nextAfter:uint?',
  'MissedConversationCount':
      'channelId:uuid conversationId:uuid messageCount:positive',
  'HistoryGap':
      'fromExclusive:uint throughCursor:positive reason:=history_unavailable countsComplete:bool missed~:[MissedConversationCount]',
  'DurableEvent':
      'eventId:uuid sequence:positive createdAt:uint type:=message_created|message_edited gatewayId:gateway channelId:uuid conversationId:uuid messageId:id direction:=app_to_hermes|hermes_to_app content:content metadata:Metadata conversation:ConversationDescriptor',
  'EventPage':
      'protocolVersion:#3 kind:=events|empty|gap deviceGeneration:uuid events:[DurableEvent] gap~:HistoryGap nextCursor:uint',
  'AckRequest': 'throughCursor:uint mediaDispositions~:[MediaDispositionInput]',
  'AckResult':
      'protocolVersion:#3 deviceGeneration:uuid throughCursor:uint mediaDispositions~:[MediaDisposition]',
  'MediaSavedDisposition':
      'eventId:uuid mediaId:uuid disposition:=saved size:size sha256:hash',
  'MediaFailedDisposition':
      'eventId:uuid mediaId:uuid disposition:=failed reason:=user_declined',
  'MediaDisposition': 'eventId:uuid mediaId:uuid disposition:=saved|failed',
  'MediaUploadIntent':
      'accountGeneration:uuid gatewayGeneration:uuid deviceId:uuid deviceGeneration:uuid channelId:uuid conversationId:uuid clientMessageId:uuid direction:=app_to_hermes mediaKind:kind mime:mime filename:filename size:size declaredSha256:hash',
  'MediaActionStatus':
      'protocolVersion:#3 type:=media_action_status gatewayId:gateway mediaActionId:uuid mediaId:uuid? state:=in_progress|outcome_unknown|cleanup_pending|retryable|ready|cancel_pending|cancelled|committed uploadIntent:MediaUploadIntent? sendIntent:SendMediaAction? verifiedSha256:hash? acceptedResult:MessageAccepted?',
  'TransientStatus':
      'version:#2 type:=transient_status channelId:uuid conversationId:uuid status:=typing|working expiresAt:uint turnId~:turnId',
  'TransientStatusClear':
      'version:#2 type:=transient_status_clear channelId:uuid conversationId:uuid',
  'TransientStatusReset': 'version:#2 type:=transient_status_reset',
  'TopologyChanged': 'version:#2 type:=topology_changed topologyRevision:uint',
  'LiveFrame': 'type:=live event:LiveEvent',
  'DurableFrame': 'type:=event event:DurableEvent',
  'DeviceRegistrationRequest': 'deviceId:uuid',
  'DeviceRegistration':
      'protocolVersion:#3 deviceId:uuid createdAt:uint deviceGeneration:uuid',
  'CapabilityProfileRequest':
      'deviceGeneration:uuid expectedRevision:uint capabilities:capabilities',
  'CapabilityProfile':
      'protocolVersion:#3 deviceId:uuid deviceGeneration:uuid capabilityRevision:uint capabilities:capabilities changed~:bool',
  'ProtocolDescriptor':
      'protocolVersion:#3 capabilities:protocolCapabilities actions:actions eventTypes:eventTypes',
  'ScopedQuery':
      'protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint',
  'ConversationListQuery':
      'protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint after:uint limit~:limit topologyRevision~:uint',
  'EventsQuery':
      'protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint after:uint limit~:limit',
  'MediaDownloadQuery':
      'protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint eventId:uuid channelId:uuid conversationId:uuid',
  'PreviewReadQuery':
      'protocolVersion:#3 accept:offer deviceId:uuid deviceGeneration:uuid capabilityRevision:uint cursor:positive eventId:uuid channelId:uuid conversationId:uuid',
  'UploadHeaders':
      'x-hermes-channel-id:uuid x-hermes-conversation-id:uuid x-client-message-id:uuid x-media-action-id:uuid x-media-kind:kind content-type:mime content-length:decimalSize x-media-sha256:hash x-media-filename-utf8:base64url',
  'ConversationError':
      'error:=conversation_not_found|conversation_deleted|revision_conflict|idempotency_conflict|topology_changed|conversation_quota_exceeded|conversation_identity_quota_exceeded',
  'BaseMetadata': 'version:#1 contentKind:=text textFormat:=plain',
  'RichMetadata':
      'version:#2 contentKind:=text textFormat:=plain|markdown replyToMessageId~:id? reactions~:[Reaction]',
  'PromptMetadata':
      'version:#2 contentKind:=prompt textFormat:=plain prompt:PromptSnapshot',
  'MediaMetadata':
      'version:#3 contentKind:=media textFormat:=plain media:MediaDescriptor recipient:MediaRecipient replyToMessageId~:id? reactions~:[Reaction]',
  'Reaction': 'actor:=hermes emoji:emoji',
  'PromptSnapshot':
      'multiSelect~:bool version:#1 body:text promptId:promptId kind:=approval|clarify options:[PromptOption] state:=open|submitted|acknowledged|response_window_closed|outdated|outcome_unknown ownerEvidence:=matching|unknown|different selectedOptionId:optionId?',
  'PromptOption': 'id:optionId label:label style~:=primary|danger',
  'MediaDescriptor':
      'mediaId:uuid kind:kind mime:mime filename:filename size:size sha256:hash',
  'MediaRecipient':
      'deviceId:uuid deviceGeneration:uuid capabilityRevisionAtEvent:uint responsibility:=fallback_only|media_required',
};
const _capabilities = <String>[
  'typed_text_actions',
  'typed_text_events',
  'history_gaps',
  'conversation_threads',
  'history_gap_counts',
  'interactive_prompts',
  'linked_threads',
  'live_stop',
  'long_text',
  'private_media',
  'reaction_snapshots',
  'reply_references',
  'rich_text_events',
  'transient_status',
  'ui_blocks_v1',
  'ui_blocks_v2',
  'ui_blocks_v3',
];
const _baseCapabilities = <String>[
  'typed_text_actions',
  'typed_text_events',
  'history_gaps',
  'conversation_threads',
];

Never _invalid() =>
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
Object? _freeze(Object? v) => switch (v) {
  Map<String, Object?>() => Map<String, Object?>.unmodifiable(
    v.map((k, v) => MapEntry(k, _freeze(v))),
  ),
  List() => List<Object?>.unmodifiable(v.map(_freeze)),
  _ => v,
};
Object? _copy(Object? v) => switch (v) {
  Map<String, Object?>() => v.map((k, v) => MapEntry(k, _copy(v))),
  List() => v.map(_copy).toList(),
  _ => v,
};
Map<String, Object?> _checked(String name, Map<String, Object?> value) {
  if (!_valid(name, value)) _invalid();
  return _freeze(value) as Map<String, Object?>;
}

bool _scalar(Object? v, int max, [int min = 1]) =>
    v is String &&
    v.runes.length >= min &&
    v.runes.length <= max &&
    v.runes.every((p) => p < 0xd800 || p > 0xdfff);

/// Checks the opaque live turn ID bound in UTF-16 code units.
bool isHermesRelayV3TurnId(Object? value) =>
    value is String && value.length <= 200 && _scalar(value, 200);

bool _matches(Object? v, String pattern) =>
    v is String && RegExp(pattern).hasMatch(v);
bool _integer(Object? v, [int min = 0, int max = 9007199254740991]) =>
    v is int && v >= min && v <= max;
bool _names(Object? v, List<String> allowed) =>
    v is List &&
    v.length <= 32 &&
    v.every((n) => n is String && allowed.contains(n)) &&
    v.toSet().length == v.length;
bool _rule(String r, Object? v) {
  if (r.endsWith('?')) {
    return v == null || _rule(r.substring(0, r.length - 1), v);
  }
  if (r.startsWith('[')) {
    return v is List &&
        v.length <= 4096 &&
        v.every((e) => _rule(r.substring(1, r.length - 1), e));
  }
  if (r.startsWith('=')) {
    return v is String && r.substring(1).split('|').contains(v);
  }
  if (r.startsWith('#')) return v is int && v == int.parse(r.substring(1));
  return switch (r) {
    'uuid' => _matches(
      v,
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$',
    ),
    'gateway' =>
      v is String &&
          v.length >= 4 &&
          v.length <= 120 &&
          _matches(v, r'^gw-[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?$'),
    'title' => _scalar(v, hermesMaximumConversationTitleScalars),
    'id' => _scalar(v, 200),
    'turnId' => isHermesRelayV3TurnId(v),
    'text' => _scalar(v, 4096),
    'caption' => _scalar(v, 4096, 0),
    'content' =>
      _scalar(v, 10000, 0) &&
          (v as String).length <= 10000 &&
          utf8.encode(v).length <= 32768,
    'label' => _scalar(v, 75),
    'emoji' => _scalar(v, 32) && utf8.encode(v as String).length <= 128,
    'uint' => _integer(v),
    'positive' => _integer(v, 1),
    'size' => _integer(v, 1, 25 * 1024 * 1024),
    'limit' => _integer(v, 1, 100),
    'bool' => v is bool,
    'hash' => _matches(v, r'^[0-9a-f]{64}$'),
    'promptId' => _matches(v, r'^[0-9a-f]{6}\.[0-9a-f]{8}$'),
    'optionId' => _matches(v, r'^[A-Za-z0-9_.-]{1,32}$'),
    'mime' =>
      v is String &&
          v.length <= 127 &&
          _matches(v, r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$'),
    'filename' =>
      _scalar(v, 255) &&
          !RegExp(r'[\x00-\x1f\x7f/\\]').hasMatch(v as String) &&
          utf8.encode(v).length <= 1024,
    'base64url' =>
      v is String && v.length <= 1366 && _matches(v, r'^[A-Za-z0-9_-]+$'),
    'decimalSize' =>
      _matches(v, r'^[1-9][0-9]*$') &&
          _integer(int.tryParse(v as String), 1, 25 * 1024 * 1024),
    'kind' => ['image', 'video', 'document', 'voice', 'audio'].contains(v),
    'capabilities' => _names(v, _capabilities),
    'protocolCapabilities' => _names(v, [
      ..._capabilities,
      'trusted_add_code_v1_r6',
      'trusted_add_auto_v1_r7',
      'device_profiles_v1',
      'membership_leave_v1',
    ]),
    'actions' => _names(v, [
      'send_text',
      'send_reply',
      'send_media',
      'stop_run',
      'answer_prompt',
    ]),
    'eventTypes' => _names(v, ['message_created', 'message_edited']),
    'offer' =>
      v is String &&
          v.length <= 4096 &&
          _names(v.split(','), _capabilities) &&
          _baseCapabilities.every(v.split(',').contains),
    'MediaDispositionInput' => [
      'MediaSavedDisposition',
      'MediaFailedDisposition',
    ].any((n) => _valid(n, v)),
    'Metadata' => [
      'BaseMetadata',
      'RichMetadata',
      'PromptMetadata',
      'MediaMetadata',
    ].any((n) => _valid(n, v)),
    'LiveEvent' => [
      'TransientStatus',
      'TransientStatusClear',
      'TransientStatusReset',
      'TopologyChanged',
    ].any((n) => _valid(n, v)),
    _ => _valid(r, v),
  };
}

bool _valid(String name, Object? raw) {
  final schema = _schemas[name];
  if (schema == null || raw is! Map<String, Object?>) return false;
  final fields = <String, String>{};
  final optional = <String>{};
  for (final field in schema.split(' ')) {
    final colon = field.indexOf(':');
    var key = field.substring(0, colon);
    if (key.endsWith('~')) {
      key = key.substring(0, key.length - 1);
      optional.add(key);
    }
    fields[key] = field.substring(colon + 1);
  }
  if (raw.keys.any((key) => !fields.containsKey(key))) return false;
  if (!fields.entries.every(
    (f) => raw.containsKey(f.key)
        ? _rule(f.value, raw[f.key])
        : optional.contains(f.key),
  )) {
    return false;
  }
  return _relations(name, raw);
}

bool _relations(String name, Map<String, Object?> v) {
  switch (name) {
    case 'ConversationDescriptor':
      return (v['updatedAt'] as int) >= (v['createdAt'] as int) &&
          (v['lifecycle'] != 'deleted' ||
              v['title'] == null && v['jobId'] == null) &&
          (v['legacyChannelId'] == null
              ? v['threadId'] == v['conversationId']
              : v['legacyChannelId'] == v['conversationId']) &&
          (v['threadId'] != null || v['legacyChannelId'] == v['channelId']) &&
          (v['origin'] != 'legacy' || v['legacyChannelId'] != null);
    case 'ConversationListPage':
      final rows = v['conversations'] as List;
      return rows.length <= 100 &&
          rows.map((d) => (d as Map)['conversationId']).toSet().length ==
              rows.length;
    case 'ConversationListQuery':
      return v['after'] == 0 || v.containsKey('topologyRevision');
    case 'HistoryGap':
      return (v['throughCursor'] as int) > (v['fromExclusive'] as int) &&
          (v['countsComplete'] == true || !v.containsKey('missed')) &&
          (!v.containsKey('missed') ||
              (v['missed'] as List).length <=
                  hermesMaximumConversationMissedCountRows);
    case 'EventPage':
      final events = v['events'] as List;
      if (v['kind'] == 'gap') {
        return events.isEmpty &&
            v['gap'] is Map &&
            v['nextCursor'] == (v['gap'] as Map)['throughCursor'];
      }
      if (v.containsKey('gap')) return false;
      if (v['kind'] == 'empty') return events.isEmpty;
      if (events.isEmpty ||
          v['nextCursor'] != (events.last as Map)['sequence']) {
        return false;
      }
      for (var i = 1; i < events.length; i++) {
        if ((events[i] as Map)['sequence'] !=
            ((events[i - 1] as Map)['sequence'] as int) + 1) {
          return false;
        }
      }
      return true;
    case 'DurableEvent':
      final d = v['conversation'] as Map;
      return [
        'channelId',
        'conversationId',
        'gatewayId',
      ].every((k) => v[k] == d[k]);
    case 'MediaActionStatus':
      final u = v['uploadIntent'] as Map?,
          send = v['sendIntent'] as Map?,
          accepted = v['acceptedResult'] as Map?;
      return (v['state'] != 'committed' ||
              accepted != null && send != null && u != null) &&
          (v['state'] == 'committed' || accepted == null) &&
          (send == null ||
              send['mediaActionId'] == v['mediaActionId'] &&
                  send['mediaId'] == v['mediaId']) &&
          (u == null ||
              send == null ||
              [
                'channelId',
                'conversationId',
                'clientMessageId',
                'mediaKind',
              ].every((k) => u[k] == send[k])) &&
          (accepted == null ||
              send == null ||
              accepted['channelId'] == send['channelId'] &&
                  accepted['conversationId'] == send['conversationId'] &&
                  accepted['messageId'] == send['clientMessageId'] &&
                  accepted['gatewayId'] == v['gatewayId']) &&
          (u == null ||
              v['verifiedSha256'] == null ||
              v['verifiedSha256'] == u['declaredSha256']);
    case 'AckRequest':
    case 'AckResult':
      return !v.containsKey('mediaDispositions') ||
          (v['mediaDispositions'] as List).isNotEmpty;
    case 'RichMetadata':
    case 'MediaMetadata':
      if (!v.containsKey('reactions')) return true;
      final reactions = v['reactions'] as List;
      return reactions.length <= 32 &&
          reactions.indexed.every(
            (e) =>
                e.$1 == 0 ||
                ((reactions[e.$1 - 1] as Map)['emoji'] as String).compareTo(
                      (e.$2 as Map)['emoji'] as String,
                    ) <
                    0,
          );
    case 'PromptSnapshot':
      final options = (v['options'] as List).cast<Map>();
      if (options.length <
              (v['kind'] == 'clarify' && v.containsKey('multiSelect')
                  ? 1
                  : 2) ||
          options.length > 5 ||
          options.map((o) => o['id']).toSet().length != options.length ||
          v['selectedOptionId'] != null &&
              !options.any((o) => o['id'] == v['selectedOptionId'])) {
        return false;
      }
      if (v['kind'] == 'clarify') {
        return options.indexed.every(
          (e) =>
              !e.$2.containsKey('style') &&
              (e.$1 == options.length - 1
                  ? e.$2['id'] == 'other' &&
                        e.$2['label'] == '✏️ Other (type your answer)'
                  : e.$2['id'] == 'c${e.$1}' && e.$1 < 4),
        );
      }
      if (v.containsKey('multiSelect')) return false;
      const variants = [
        [
          ['once', 'Allow Once', 'primary'],
          ['deny', 'Deny', 'danger'],
        ],
        [
          ['once', 'Allow Once', 'primary'],
          ['session', 'Allow Session'],
          ['deny', 'Deny', 'danger'],
        ],
        [
          ['once', 'Allow Once', 'primary'],
          ['session', 'Allow Session'],
          ['always', 'Always Allow'],
          ['deny', 'Deny', 'danger'],
        ],
        [
          ['once', 'Approve Once', 'primary'],
          ['always', 'Always Approve'],
          ['cancel', 'Cancel', 'danger'],
        ],
      ];
      return variants.any(
        (a) =>
            a.length == options.length &&
            a.indexed.every(
              (e) =>
                  e.$2[0] == options[e.$1]['id'] &&
                  e.$2[1] == options[e.$1]['label'] &&
                  (e.$2.length == 2
                      ? options[e.$1]['style'] == null
                      : e.$2[2] == options[e.$1]['style']),
            ),
      );
    case 'ProtocolDescriptor':
      final c = (v['capabilities'] as List).cast<String>(),
          a = (v['actions'] as List).cast<String>();
      return _baseCapabilities.every(c.contains) &&
          a.contains('send_text') &&
          [
            'message_created',
            'message_edited',
          ].every((v['eventTypes'] as List).contains) &&
          [
            ['send_reply', 'reply_references'],
            ['send_media', 'private_media'],
            ['answer_prompt', 'interactive_prompts'],
            ['stop_run', 'live_stop'],
          ].every((pair) => a.contains(pair[0]) == c.contains(pair[1]));
    default:
      return true;
  }
}

// SPDX-License-Identifier: MIT
import 'dart:convert';
import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import 'hermes_relay_protocol_v3.dart';
import 'hermes_conversation_wire.dart';
import '../../features/hermes/hermes_conversation_repository.dart';

import '../../core/database/tables.dart';
import '../../features/hermes/hermes_messenger.dart';
import '../../features/hermes/hermes_media.dart';
import '../../features/hermes/hermes_rich_message.dart';
import '../../features/hermes/hermes_prompt.dart';

const _wireEventKeys = <String>{
  'eventId',
  'sequence',
  'createdAt',
  'type',
  'gatewayId',
  'channelId',
  'messageId',
  'direction',
  'content',
};
const _wireEventV2Keys = <String>{..._wireEventKeys, 'metadata'};
const _wireEventMetadataBaseKeys = <String>{
  'version',
  'contentKind',
  'textFormat',
};
const _wireEventMetadataRichKeys = <String>{
  ..._wireEventMetadataBaseKeys,
  'replyToMessageId',
  'reactions',
};
const _wireEventMetadataPromptKeys = <String>{
  ..._wireEventMetadataBaseKeys,
  'prompt',
};

/// Validated relay event whose direction and timestamp are authoritative.
final class HermesRelayEventDto {
  const HermesRelayEventDto._({
    required this.eventId,
    required this.sequence,
    required this.createdAt,
    required this.type,
    required this.gatewayId,
    required this.channelId,
    required this.messageId,
    required this.direction,
    required this.content,
    required this.metadata,
    this.conversation,
  });

  factory HermesRelayEventDto.fromJson(Map<String, Object?> json) =>
      HermesRelayEventDto._parse(
        json,
        metadata: null,
        effectiveCapabilities: const {},
      );

  factory HermesRelayEventDto.fromVersionedJson(
    Map<String, Object?> json, {
    required int protocolVersion,
    required Set<String> effectiveCapabilities,
  }) {
    if (protocolVersion == 2) {
      return HermesRelayEventDto.fromV2Json(
        json,
        effectiveCapabilities: effectiveCapabilities,
      );
    }
    final event = HermesRelayV3DurableEvent.fromJson(json);
    final descriptor = event.conversation;
    if (event.gatewayId != descriptor.gatewayId ||
        event.channelId != descriptor.channelId ||
        event.conversationId != descriptor.conversationId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
    final normalized = Map<String, Object?>.of(json)
      ..remove('conversationId')
      ..remove('conversation')
      ..['channelId'] = event.conversationId;
    final parsed = HermesRelayEventDto.fromV2Json(
      normalized,
      effectiveCapabilities: effectiveCapabilities,
    );
    return HermesRelayEventDto._(
      eventId: parsed.eventId,
      sequence: parsed.sequence,
      createdAt: parsed.createdAt,
      type: parsed.type,
      gatewayId: parsed.gatewayId,
      channelId: parsed.channelId,
      messageId: parsed.messageId,
      direction: parsed.direction,
      content: parsed.content,
      metadata: parsed.metadata,
      conversation: hermesConversationSnapshotEntry(descriptor),
    );
  }

  factory HermesRelayEventDto.fromV2Json(
    Map<String, Object?> json, {
    Set<String> effectiveCapabilities = const {
      'typed_text_actions',
      'typed_text_events',
      'history_gaps',
    },
  }) {
    _requireExactKeys(json, _wireEventV2Keys);
    final metadataJson = _wireObject(json['metadata']);
    final metadataVersion = metadataJson['version'];
    if (metadataVersion is! int) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
    }
    final metadata = switch ((metadataVersion, metadataJson['contentKind'])) {
      (3, 'media') => _parseMediaMetadata(metadataJson, effectiveCapabilities),
      (1, 'text') => _parseBaseMetadata(metadataJson),
      (2, 'text') => _parseRichMetadata(metadataJson, effectiveCapabilities),
      (2, 'prompt') => _parsePromptMetadata(
        metadataJson,
        effectiveCapabilities,
      ),
      _ => throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidType,
      ),
    };
    final legacyJson = Map<String, Object?>.of(json)..remove('metadata');
    return HermesRelayEventDto._parse(
      legacyJson,
      metadata: metadata,
      effectiveCapabilities: effectiveCapabilities,
    );
  }

  static HermesRelayEventDto _parse(
    Map<String, Object?> json, {
    required HermesRelayEventMetadata? metadata,
    required Set<String> effectiveCapabilities,
  }) {
    _requireExactKeys(json, _wireEventKeys);
    final eventId = _requiredId(json['eventId']);
    final gatewayId = _requiredId(json['gatewayId']);
    final channelId = _requiredId(json['channelId']);
    final messageId = _requiredId(json['messageId']);
    final sequence = json['sequence'];
    if (sequence is! int || sequence <= 0 || sequence > 9007199254740991) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    final createdAtValue = json['createdAt'];
    if (createdAtValue is! int ||
        createdAtValue < 0 ||
        createdAtValue > 9007199254740991) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidTimestamp,
      );
    }
    late final DateTime createdAt;
    try {
      createdAt = DateTime.fromMillisecondsSinceEpoch(
        createdAtValue,
        isUtc: true,
      );
    } on ArgumentError {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidTimestamp,
      );
    }
    if (createdAt.millisecondsSinceEpoch != createdAtValue) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidTimestamp,
      );
    }
    final type = switch (json['type']) {
      'message_created' => HermesRelayEventType.messageCreated,
      'message_edited' => HermesRelayEventType.messageEdited,
      _ => throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidType,
      ),
    };
    final direction = switch (json['direction']) {
      'app_to_hermes' => HermesRelayEventDirection.appToHermes,
      'hermes_to_app' => HermesRelayEventDirection.hermesToApp,
      _ => throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidDirection,
      ),
    };
    final content = json['content'];
    final acceptsLongText =
        direction == HermesRelayEventDirection.hermesToApp &&
        metadata?.prompt == null &&
        metadata?.media == null &&
        effectiveCapabilities.contains('long_text');
    if (content is! String ||
        (acceptsLongText
            ? !isHermesBoundedReceivedText(content)
            : (content.isEmpty && metadata?.media == null) ||
                  content.runes.length > hermesMaximumTextCharacters)) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidContent,
      );
    }
    if (metadata?.media != null &&
        (content.length > hermesMaximumTextCharacters ||
            utf8.decode(utf8.encode(content)) != content)) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidContent,
      );
    }
    return HermesRelayEventDto._(
      eventId: eventId,
      sequence: sequence,
      createdAt: createdAt,
      type: type,
      gatewayId: gatewayId,
      channelId: channelId,
      messageId: messageId,
      direction: direction,
      content: content,
      metadata: metadata,
    );
  }

  final String eventId;
  final int sequence;
  final DateTime createdAt;
  final HermesRelayEventType type;
  final String gatewayId;
  final String channelId;
  final String messageId;
  final HermesRelayEventDirection direction;
  final String content;
  final HermesRelayEventMetadata? metadata;
  final HermesConversationSnapshotEntry? conversation;

  HermesRemoteEvent toRemoteEvent() {
    final localDirection = switch (direction) {
      HermesRelayEventDirection.appToHermes => HermesMessageDirection.outbound,
      HermesRelayEventDirection.hermesToApp => HermesMessageDirection.inbound,
    };
    return HermesRemoteEvent(
      kind: switch (type) {
        HermesRelayEventType.messageCreated => HermesRemoteEventKind.message,
        HermesRelayEventType.messageEdited => HermesRemoteEventKind.edit,
      },
      channelId: channelId,
      eventId: eventId,
      relayMessageId: messageId,
      clientMessageId: direction == HermesRelayEventDirection.appToHermes
          ? messageId
          : null,
      sequence: sequence,
      direction: localDirection,
      text: content,
      createdAt: createdAt,
      metadata: metadata?.toRemoteMetadata(),
      prompt: metadata?.prompt,
      media: metadata?.media,
      conversation: conversation,
    );
  }
}

/// Metadata required on protocol-v2 plain-text events.
final class HermesRelayEventMetadata {
  const HermesRelayEventMetadata._({
    required this.version,
    required this.textFormat,
    required this.replyToMessageId,
    required this.reactions,
    required this.prompt,
    this.media,
  });

  final int version;
  final HermesTextFormat textFormat;
  final HermesMetadataField<String> replyToMessageId;
  final HermesMetadataField<List<HermesReaction>> reactions;
  final HermesPrompt? prompt;
  final HermesMediaEvent? media;

  String get contentKind => media != null
      ? 'media'
      : prompt == null
      ? 'text'
      : 'prompt';

  HermesRichEventMetadata? toRemoteMetadata() => prompt == null
      ? HermesRichEventMetadata(
          version: media == null ? version : 2,
          textFormat: textFormat,
          replyToRelayMessageId: replyToMessageId,
          reactions: reactions,
        )
      : null;
}

enum HermesRelayEventType { messageCreated, messageEdited }

enum HermesRelayEventDirection { appToHermes, hermesToApp }

enum HermesRelayWireFailure {
  invalidShape,
  invalidId,
  invalidSequence,
  invalidTimestamp,
  invalidType,
  invalidDirection,
  invalidContent,
}

/// Fail-closed error for malformed or unsupported relay event data.
final class HermesRelayWireException with LoggableError implements Exception {
  const HermesRelayWireException(this.failure);

  final HermesRelayWireFailure failure;

  @override
  String get errorCode => AppErrorCode.providerApiError;

  @override
  Map<String, LogValue> get fields => {
    'errorCode': LogValue.errorCode(errorCode),
    'requestStage': LogValue.token('response_validation'),
    'failureClass': LogValue.token('protocol'),
    'wireFault': LogValue.name(failure),
    'httpStatus': LogValue.count(0),
    'relayCode': LogValue.token('none'),
    'socketFault': LogValue.token('other'),
    'lifecycleState': LogValue.token('unknown'),
  };

  @override
  String toString() => 'HermesRelayWireException(${failure.name})';
}

String _requiredId(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.runes.length > hermesMaximumIdCharacters) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
  }
  return value;
}

Map<String, Object?> _wireObject(Object? value) {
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
  return result;
}

void _requireExactKeys(Map<String, Object?> value, Set<String> expected) {
  final keys = value.keys.toSet();
  if (keys.difference(expected).isNotEmpty ||
      expected.difference(keys).isNotEmpty) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
}

HermesRelayEventMetadata _parseBaseMetadata(Map<String, Object?> metadata) {
  _requireExactKeys(metadata, _wireEventMetadataBaseKeys);
  if (metadata['textFormat'] != 'plain') {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
  return const HermesRelayEventMetadata._(
    version: 1,
    textFormat: HermesTextFormat.plain,
    replyToMessageId: HermesMetadataField<String>.absent(),
    reactions: HermesMetadataField<List<HermesReaction>>.absent(),
    prompt: null,
  );
}

HermesRelayEventMetadata _parseRichMetadata(
  Map<String, Object?> metadata,
  Set<String> capabilities,
) {
  final keys = metadata.keys.toSet();
  if (keys.difference(_wireEventMetadataRichKeys).isNotEmpty ||
      !_wireEventMetadataBaseKeys.every(keys.contains)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final format = switch (metadata['textFormat']) {
    'plain' => HermesTextFormat.plain,
    'markdown' when capabilities.contains('rich_text_events') =>
      HermesTextFormat.markdown,
    _ => throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidType,
    ),
  };
  final hasReply = keys.contains('replyToMessageId');
  if (hasReply && !capabilities.contains('reply_references')) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final rawReply = metadata['replyToMessageId'];
  if (hasReply && rawReply != null) _requiredId(rawReply);

  final hasReactions = keys.contains('reactions');
  if (hasReactions && !capabilities.contains('reaction_snapshots')) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final reactions = hasReactions
      ? _wireReactions(metadata['reactions'])
      : const <HermesReaction>[];
  return HermesRelayEventMetadata._(
    version: 2,
    textFormat: format,
    replyToMessageId: hasReply
        ? HermesMetadataField<String>.present(rawReply as String?)
        : const HermesMetadataField<String>.absent(),
    reactions: hasReactions
        ? HermesMetadataField<List<HermesReaction>>.present(reactions)
        : const HermesMetadataField<List<HermesReaction>>.absent(),
    prompt: null,
  );
}

HermesRelayEventMetadata _parsePromptMetadata(
  Map<String, Object?> metadata,
  Set<String> capabilities,
) {
  _requireExactKeys(metadata, _wireEventMetadataPromptKeys);
  if (metadata['textFormat'] != 'plain' ||
      !capabilities.contains('interactive_prompts')) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
  final raw = _wireObject(metadata['prompt']);
  _requireExactKeys(raw, {
    'version',
    'body',
    'promptId',
    'kind',
    'options',
    'state',
    'ownerEvidence',
    'selectedOptionId',
    if (raw.containsKey('multiSelect')) 'multiSelect',
  });
  if (raw['version'] is! int || raw['version'] != 1) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
  final body = raw['body'];
  final promptId = raw['promptId'];
  if (body is! String ||
      !isHermesPromptScalarText(body, hermesMaximumPromptBodyCharacters) ||
      promptId is! String ||
      !isHermesPromptId(promptId)) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidContent);
  }
  final kind = switch (raw['kind']) {
    'approval' => HermesPromptKind.approval,
    'clarify' => HermesPromptKind.clarify,
    _ => throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidType,
    ),
  };
  final options = <HermesPromptOption>[];
  final rawOptions = raw['options'];
  if (rawOptions is! List || rawOptions.isEmpty || rawOptions.length > 5) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  for (final rawOption in rawOptions) {
    final option = _wireObject(rawOption);
    final keys = option.keys.toSet();
    if (!keys.containsAll({'id', 'label'}) ||
        keys.difference({'id', 'label', 'style'}).isNotEmpty) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final id = option['id'];
    final label = option['label'];
    if (id is! String ||
        label is! String ||
        !isHermesPromptOptionId(id) ||
        !isHermesPromptScalarText(
          label,
          hermesMaximumPromptOptionLabelCharacters,
        )) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidContent,
      );
    }
    final style = keys.contains('style')
        ? switch (option['style']) {
            'primary' => HermesPromptOptionStyle.primary,
            'danger' => HermesPromptOptionStyle.danger,
            _ => throw const HermesRelayWireException(
              HermesRelayWireFailure.invalidType,
            ),
          }
        : null;
    options.add(HermesPromptOption(id: id, label: label, style: style));
  }
  if (raw.containsKey('multiSelect') && raw['multiSelect'] is! bool) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
  if (!isValidHermesPromptOptions(
    kind,
    options,
    multiSelect: raw['multiSelect'] as bool?,
  )) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final state = switch (raw['state']) {
    'open' => HermesPromptState.open,
    'submitted' => HermesPromptState.submitted,
    'acknowledged' => HermesPromptState.acknowledged,
    'response_window_closed' => HermesPromptState.responseWindowClosed,
    'outdated' => HermesPromptState.outdated,
    'outcome_unknown' => HermesPromptState.outcomeUnknown,
    _ => throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidType,
    ),
  };
  final ownerEvidence = switch (raw['ownerEvidence']) {
    'matching' => HermesPromptOwnerEvidence.matching,
    'unknown' => HermesPromptOwnerEvidence.unknown,
    'different' => HermesPromptOwnerEvidence.different,
    _ => throw const HermesRelayWireException(
      HermesRelayWireFailure.invalidType,
    ),
  };
  final selectedOptionId = raw['selectedOptionId'];
  if (selectedOptionId != null &&
      (selectedOptionId is! String ||
          !options.any((option) => option.id == selectedOptionId))) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  return HermesRelayEventMetadata._(
    version: 2,
    textFormat: HermesTextFormat.plain,
    replyToMessageId: const HermesMetadataField<String>.absent(),
    reactions: const HermesMetadataField<List<HermesReaction>>.absent(),
    prompt: HermesPrompt(
      body: body,
      multiSelect: raw['multiSelect'] as bool?,
      promptId: promptId,
      kind: kind,
      options: options,
      state: state,
      ownerEvidence: ownerEvidence,
      selectedOptionId: selectedOptionId as String?,
    ),
  );
}

List<HermesReaction> _wireReactions(Object? value) {
  if (value is! List || value.length > hermesMaximumReactionPairs) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final reactions = <HermesReaction>[];
  String? previous;
  for (final raw in value) {
    final item = _wireObject(raw);
    _requireExactKeys(item, const {'actor', 'emoji'});
    final emoji = item['emoji'];
    if (item['actor'] != 'hermes' ||
        emoji is! String ||
        emoji.isEmpty ||
        emoji.runes.length > hermesMaximumReactionEmojiCharacters ||
        utf8.encode(emoji).length > hermesMaximumReactionEmojiBytes ||
        (previous != null && previous.compareTo(emoji) >= 0)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    reactions.add(
      HermesReaction(actor: HermesReactionActor.hermes, emoji: emoji),
    );
    previous = emoji;
  }
  return List.unmodifiable(reactions);
}

HermesRelayEventMetadata _parseMediaMetadata(
  Map<String, Object?> metadata,
  Set<String> capabilities,
) {
  if (!capabilities.contains('private_media') ||
      metadata['textFormat'] != 'plain') {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
  final raw = _wireObject(metadata['media']);
  _requireExactKeys(raw, const {
    'mediaId',
    'kind',
    'mime',
    'filename',
    'size',
    'sha256',
  });
  final recipient = _wireObject(metadata['recipient']);
  _requireExactKeys(recipient, const {
    'deviceId',
    'deviceGeneration',
    'capabilityRevisionAtEvent',
    'responsibility',
  });
  final rich = Map<String, Object?>.of(metadata)
    ..remove('media')
    ..remove('recipient');
  final decoration = _parseRichMetadata(rich, capabilities);
  final mediaId = raw['mediaId'];
  final kind = raw['kind'];
  final mime = raw['mime'];
  final name = raw['filename'];
  final size = raw['size'];
  final digest = raw['sha256'];
  final device = recipient['deviceId'];
  final generation = recipient['deviceGeneration'];
  final revision = recipient['capabilityRevisionAtEvent'];
  if (mediaId is! String ||
      kind is! String ||
      mime is! String ||
      name is! String ||
      size is! int ||
      digest is! String ||
      device is! String ||
      generation is! String ||
      revision is! int) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
  }
  final parsedKind = HermesMediaKind.values
      .where((value) => value.name == kind)
      .firstOrNull;
  final responsibility = switch (recipient['responsibility']) {
    'media_required' => HermesMediaResponsibility.mediaRequired,
    'fallback_only' => HermesMediaResponsibility.fallbackOnly,
    _ => null,
  };
  if (parsedKind == null || responsibility == null) {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidType);
  }
  final media = HermesMediaEvent(
    mediaId: mediaId,
    kind: parsedKind,
    mimeType: mime,
    displayName: name,
    size: size,
    sha256: digest,
    deviceId: device,
    deviceGeneration: generation,
    capabilityRevision: revision,
    responsibility: responsibility,
  );
  try {
    media.validate();
  } on FormatException {
    throw const HermesRelayWireException(HermesRelayWireFailure.invalidContent);
  }
  return HermesRelayEventMetadata._(
    version: 3,
    textFormat: HermesTextFormat.plain,
    replyToMessageId: decoration.replyToMessageId,
    reactions: decoration.reactions,
    prompt: null,
    media: media,
  );
}

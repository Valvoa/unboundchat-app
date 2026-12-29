// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../core/database/database.dart' show Message;
import '../../../core/database/tables.dart' show MessageRole, MessageStatus;

/// Why a voice message was not sent, saved as `requestMetadata.voiceSend` on
/// its user row. The recording stays; the row never reaches the model.
enum VoiceSendFailure {
  transcriptionFailed('transcription_failed'),
  noSpeech('no_speech');

  const VoiceSendFailure(this.wireName);

  final String wireName;
}

const voiceSendMetadataKey = 'voiceSend';

/// The saved voice-send failure, or null when the metadata is absent,
/// malformed or carries no recognized marker.
VoiceSendFailure? voiceSendFailureFromRequestMetadata(String? requestMetadata) {
  final value = _decode(requestMetadata)?[voiceSendMetadataKey];
  for (final failure in VoiceSendFailure.values) {
    if (failure.wireName == value) return failure;
  }
  return null;
}

/// [requestMetadata] with the failure marker merged in; other keys are kept.
String withVoiceSendFailure(String? requestMetadata, VoiceSendFailure failure) {
  return jsonEncode({
    ...?_decode(requestMetadata),
    voiceSendMetadataKey: failure.wireName,
  });
}

/// A user voice message whose transcription failed. Neither its placeholder
/// nor a caption typed with the recording may reach the model.
bool isUnsentVoiceMessage(Message message) =>
    message.role == MessageRole.user &&
    message.status == MessageStatus.failed &&
    _decode(message.requestMetadata)?[voiceSendMetadataKey] != null;

Map<String, Object?>? _decode(String? requestMetadata) {
  if (requestMetadata == null || requestMetadata.isEmpty) return null;
  try {
    final decoded = jsonDecode(requestMetadata);
    return decoded is Map ? decoded.cast<String, Object?>() : null;
    // log-hygiene: ignore malformed legacy metadata carries no voice marker;
    // the row then keeps its ordinary send and display behaviour.
  } on FormatException {
    return null;
  }
}

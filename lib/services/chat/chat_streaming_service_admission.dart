// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

extension _ChatStreamingServiceAdmission on ChatStreamingService {
  Future<bool> _admitActiveLocalConversation({
    required int conversationId,
    required LocalDataIdentity identity,
    required GenerationAdmissionReservation? reservation,
  }) async {
    try {
      _requireCurrentIdentity(identity);
      final lease = _ref
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(identity);
      try {
        final active = await _isActiveLocalConversation(conversationId);
        _requireCurrentIdentity(identity);
        if (!active) reservation?.release();
        return active;
      } finally {
        lease.release();
      }
    } catch (error) {
      reservation?.release();
      rethrow;
    }
  }

  void _requireCurrentIdentity(
    LocalDataIdentity identity, [
    GenerationAdmissionReservation? reservation,
  ]) {
    if (_ref.read(localDataIdentityProvider) == identity &&
        _ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready) {
      return;
    }
    reservation?.release();
    throw const LocalDataWorkAdmissionException();
  }

  Future<bool> _isActiveLocalConversation(int conversationId) async {
    final conversation = await _ref
        .read(conversationRepositoryProvider)
        .getConversation(conversationId);
    return conversation != null &&
        !conversation.isDeleted &&
        conversation.kind == tables.ConversationKind.local;
  }
}

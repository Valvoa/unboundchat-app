// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

const Set<String> _defaultConversationTitles = {
  'محادثة جديدة',
  'Nový chat',
  'Ny chat',
  'Neuer Chat',
  'Νέα συνομιλία',
  'New Chat',
  'Nuevo chat',
  'گفتگوی جدید',
  'Uusi keskustelu',
  'Nouveau chat',
  "צ'אט חדש",
  'नई चैट',
  'Új csevegés',
  'Obrolan Baru',
  'Nuova chat',
  '新しいチャット',
  '새 채팅',
  'Perbualan Baharu',
  'Ny samtale',
  'Nieuwe chat',
  'Nowy czat',
  'Nova conversa',
  'Chat nou',
  'Новый чат',
  'Ny chatt',
  'แชทใหม่',
  'Yeni Sohbet',
  'Новий чат',
  'Cuộc trò chuyện mới',
  '新对话',
  '新對話',
};

bool _isDefaultConversationTitle(String title) {
  final normalized = title.trim();
  return normalized.isEmpty || _defaultConversationTitles.contains(normalized);
}

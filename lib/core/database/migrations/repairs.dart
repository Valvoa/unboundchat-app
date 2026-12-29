// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

const List<String> _defaultConversationTitles = [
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
];

extension DatabaseRepairs on AppDatabase {
  Future<void> repairAgenticPlaceholderTitles() async {
    if (!await tableExists('conversations') ||
        !await tableExists('messages') ||
        !await columnExists('conversations', 'is_agentic')) {
      return;
    }

    final placeholders = List.filled(
      _defaultConversationTitles.length,
      '?',
    ).join(', ');
    final variables = [
      for (final title in _defaultConversationTitles)
        Variable.withString(title),
    ];
    final candidate = await customSelect(
      'SELECT 1 FROM conversations '
      'WHERE is_agentic = 1 AND is_deleted = 0 '
      'AND title IN ($placeholders) LIMIT 1',
      variables: variables,
    ).getSingleOrNull();
    if (candidate == null) return;

    const normalizedContent =
        "trim(replace(replace(m.content, char(13), ' '), char(10), ' '))";

    await customUpdate(
      '''
      UPDATE conversations
      SET title = (
        SELECT CASE
          WHEN length($normalizedContent) > 40
            THEN substr($normalizedContent, 1, 40) || '...'
          ELSE $normalizedContent
        END
        FROM messages m
        WHERE m.conversation_id = conversations.id
          AND m.role = 'user'
          AND m.is_deleted = 0
          AND length($normalizedContent) > 0
          AND $normalizedContent NOT IN (
            '[Files attached]',
            '[Document attached]',
            '[Image attached]',
            '[Voice message]'
          )
        ORDER BY m.created_at ASC, m.id ASC
        LIMIT 1
      )
      WHERE is_agentic = 1
        AND is_deleted = 0
        AND title IN ($placeholders)
        AND EXISTS (
          SELECT 1
          FROM messages m
          WHERE m.conversation_id = conversations.id
            AND m.role = 'user'
            AND m.is_deleted = 0
            AND length($normalizedContent) > 0
            AND $normalizedContent NOT IN (
              '[Files attached]',
              '[Document attached]',
              '[Image attached]',
              '[Voice message]'
            )
        )
      ''',
      variables: variables,
      updates: {conversations},
    );
  }

  Future<void> ensureAgentArtifactRevisionColumns() async {
    if (!await tableExists('agent_artifact_revisions')) return;
    if (!await columnExists('agent_artifact_revisions', 'created_by')) {
      await customStatement(
        "ALTER TABLE agent_artifact_revisions "
        "ADD COLUMN created_by TEXT NOT NULL DEFAULT 'agent'",
      );
    }
  }

  Future<void> recoverHermesOutboxAfterLocalStartup() async {
    if (!await tableExists('hermes_outbox_items') ||
        !await columnExists('hermes_outbox_items', 'state') ||
        !await columnExists('hermes_outbox_items', 'first_attempt_at')) {
      return;
    }
    final now = DateTime.now().toUtc();
    final nowSeconds = now.millisecondsSinceEpoch ~/ 1000;
    final reviewBoundarySeconds =
        now.subtract(const Duration(days: 28)).millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      '''
      UPDATE hermes_outbox_items
      SET state = CASE
            WHEN first_attempt_at IS NULL
              OR first_attempt_at <= ?
              OR first_attempt_at > ?
              OR last_attempt_at > ?
            THEN 'needsReview'
            ELSE 'backoff'
          END,
          attempt_fence = attempt_fence + 1,
          next_attempt_at = CASE
            WHEN first_attempt_at IS NULL
              OR first_attempt_at <= ?
              OR first_attempt_at > ?
              OR last_attempt_at > ?
            THEN NULL
            ELSE ?
          END,
          reason_code = CASE
            WHEN first_attempt_at > ? OR last_attempt_at > ?
            THEN 'clockInconsistent'
            WHEN first_attempt_at IS NULL
            THEN 'legacyAttemptUnknown'
            WHEN first_attempt_at <= ?
            THEN 'retryWindowExpired'
            ELSE 'interruptedAttempt'
          END,
          updated_at = ?
      WHERE state = 'attempting'
      ''',
      [
        reviewBoundarySeconds,
        nowSeconds,
        nowSeconds,
        reviewBoundarySeconds,
        nowSeconds,
        nowSeconds,
        nowSeconds,
        nowSeconds,
        nowSeconds,
        reviewBoundarySeconds,
        nowSeconds,
      ],
    );
  }
}

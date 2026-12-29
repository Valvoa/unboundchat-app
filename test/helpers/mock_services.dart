// SPDX-License-Identifier: MIT
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/folders/data/repositories/folder_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/export/export_service.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/features/chat/data/repositories/tool_data_repository.dart';

import 'settings_account_authority.dart';

// Storage & encryption
class MockSecureStorageService extends Mock implements SecureStorageService {}

class MockSyncEncryptionService extends Mock implements SyncEncryptionService {}

class MockSyncQueueManager extends Mock implements SyncQueueManager {}

// API services
class MockOpenRouterService extends Mock implements OpenRouterService {}

class MockOpenAIService extends Mock implements OpenAIService {}

class MockGeminiService extends Mock implements GeminiService {}

// Chat & streaming
class MockChatStreamingService extends Mock implements ChatStreamingService {
  @override
  Future<StreamingSession?> startStreaming({
    required int conversationId,
    required int? assistantMessageId,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required String userMessage,
    LocalDataIdentity? capturedIdentity,
    AiTransferConsentOperation? transferOperation,
    ModelSettings? settings,
    bool webSearchEnabled = false,
    List<Map<String, dynamic>>? tools,
    int maxToolIterations = 5,
    GenerationAdmissionReservation? admissionReservation,
    Future<Message?> Function()? createAssistantMessage,
    Future<void> Function()? onStreamStarted,
  }) {
    final mocked = super.noSuchMethod(
      Invocation.method(#startStreaming, const [], {
        #conversationId: conversationId,
        #assistantMessageId: assistantMessageId,
        #model: model,
        #messages: messages,
        #userMessage: userMessage,
        #capturedIdentity: capturedIdentity,
        #settings: settings,
        #webSearchEnabled: webSearchEnabled,
        #tools: tools,
        #maxToolIterations: maxToolIterations,
        #admissionReservation: admissionReservation,
        #createAssistantMessage: createAssistantMessage,
        #onStreamStarted: onStreamStarted,
      }),
    );
    if (mocked != null) return mocked as Future<StreamingSession?>;

    return () async {
      final createdMessage = await createAssistantMessage?.call();
      final resolvedAssistantMessageId =
          assistantMessageId ?? createdMessage?.id;
      if (resolvedAssistantMessageId == null) return null;
      await onStreamStarted?.call();
      return StreamingSession(
        conversationId: conversationId,
        assistantMessageId: resolvedAssistantMessageId,
        model: model,
        localDataIdentity: capturedIdentity ?? const LocalDataIdentity.guest(),
        webSearchEnabled: webSearchEnabled,
        maxToolIterations: maxToolIterations,
        admissionReservation: admissionReservation,
      )..isComplete = true;
    }();
  }
}

// Free tier
class MockFreeTierService extends Mock implements FreeTierService {}

// Repositories
class MockConversationRepository extends Mock
    implements ConversationRepository {}

class MockMessageRepository extends Mock implements MessageRepository {}

class MockFolderRepository extends Mock implements FolderRepository {}

// Export & backup
class MockExportService extends Mock implements ExportService {}

class MockBackupService extends Mock implements BackupService {}

// Security
class MockAppLockService extends Mock implements AppLockService {}

// Sync
class MockSyncService extends Mock implements SyncService {}

class MockSyncAuthService extends Mock implements SyncAuthService {
  MockSyncAuthService() {
    when(() => currentState).thenReturn(SyncAuthState.unauthenticated);
    when(() => authStateStream).thenAnswer((_) => const Stream.empty());
  }

  /// Session authority of every mocked cloud account read; clear `current` to
  /// model a session that changed after the read.
  final cloudReadAuthority = TestAccountAuthority();

  /// Stubs and verifications stay on [getCloudAccountState].
  @override
  Future<CloudAccountRead> readCloudAccountState({
    bool allowSameIdentityTransition = false,
  }) async =>
      CloudAccountRead(await getCloudAccountState(), cloudReadAuthority);

  MockEncryptionIdentityOperation stubEncryptionIdentityOperation({
    required String owner,
    bool hasPendingJournal = false,
  }) {
    final operation = MockEncryptionIdentityOperation();
    final authority = TestAccountAuthority();
    when(() => operation.owner).thenReturn(owner);
    when(() => operation.hasPendingJournal).thenReturn(hasPendingJournal);
    when(operation.close).thenAnswer((_) async {});
    when(captureAccountOperationAuthority).thenReturn(authority);
    when(captureEncryptionIdentityOperation).thenAnswer((_) async => operation);
    return operation;
  }
}

class MockEncryptionIdentityOperation extends Mock
    implements SyncEncryptionIdentityOperation {
  @override
  Future<T> guardKeyMaterial<T>(Future<T> Function() action) => action();
}

// Placeholder for adapter-level tests that need to stub Supabase calls
// directly (e.g. fluent .from(...).select() chains). Most sync tests
// should go through FakeSyncServer (see test/helpers/fake_sync_server.dart);
// reach for this only when a test needs to assert on the SupabaseClient
// surface itself.
class MockSupabaseClient extends Mock implements SupabaseClient {}

// Tools
class MockToolDataRepository extends Mock implements ToolDataRepository {}

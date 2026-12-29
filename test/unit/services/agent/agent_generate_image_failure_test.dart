// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

/// Runs the request like the real recorder: the provider error propagates.
class _PassThroughRecorder extends Mock implements GenerationCostRecorder {
  String? capturedGenerationId;

  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    final attempt = PaidGenerationAttempt();
    try {
      return await request(attempt);
    } finally {
      capturedGenerationId = attempt.generationId;
    }
  }
}

void main() {
  late AppDatabase db;
  late AgentWorkspaceRepository workspaceRepository;
  late AgentRun run;

  setUp(() async {
    db = createTestDatabase();
    workspaceRepository = AgentWorkspaceRepository(db);
    run = await AgentRunRepository(
      db,
    ).createRun(query: 'image', title: 'image');
  });

  tearDown(() => db.close());

  AgentCapabilityCall call() => AgentCapabilityCall(
    run: run,
    name: 'agent_generate_image',
    arguments: const {'prompt': 'A lighthouse at dusk'},
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_generate_image'},
    ),
    modelId: 'openai/gpt-6.1-sol',
  );

  /// A capability whose image stream yields its generation ID, then fails.
  (AgentGenerateImageCapability, _PassThroughRecorder) failingWith(
    Object error,
  ) {
    final client = MockOpenRouterService();
    when(() => client.consentAdmission).thenReturn(null);
    when(() => client.isFreeTier).thenReturn(false);
    when(
      () => client.streamMessage(
        transferPurpose: any(named: 'transferPurpose'),
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        supportsImageGeneration: any(named: 'supportsImageGeneration'),
        zdrEnabled: any(named: 'zdrEnabled'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
      ),
    ).thenAnswer((_) async* {
      yield const StreamingChunk(generationId: 'gen-image-1');
      throw error;
    });
    final recorder = _PassThroughRecorder();
    return (
      AgentGenerateImageCapability(
        workspaceRepository,
        client,
        recorder,
        const [
          UnifiedModel(
            id: 'google/gemini-2.5-flash-image',
            name: 'Nano Banana',
            provider: ApiProviderType.openRouter,
            supportsImageGeneration: true,
          ),
        ],
      ),
      recorder,
    );
  }

  test('an oversized image event is a typed, non-retryable failure', () async {
    final (capability, recorder) = failingWith(
      OpenRouterException(
        'The response was too large to process.',
        code: ApiErrorCode.responseTooLarge,
      ),
    );

    final result = await capability.execute(call());

    expect(result.hasError, isTrue);
    expect(result.error, contains('larger than this app can receive'));
    expect(result.data['error'], 'image_provider_failed');
    expect(result.data['error_code'], AppErrorCode.apiSseProtocolViolation);
    expect(result.data['retryable'], isFalse);
    expect(result.data['hint'], contains('Do not retry'));
    // The accepted request stays attributable for cost settlement.
    expect(recorder.capturedGenerationId, 'gen-image-1');
    expect(await workspaceRepository.getFiles(run.id), isEmpty);
  });

  test('a dropped image stream says one retry at most', () async {
    final (capability, _) = failingWith(
      OpenRouterException(
        'An error occurred while processing the response.',
        code: 'stream_error',
      ),
    );

    final result = await capability.execute(call());

    expect(result.hasError, isTrue);
    expect(result.error, contains('connection to the image model failed'));
    expect(result.data['error_code'], AppErrorCode.apiUnclassified);
    expect(result.data['retryable'], isTrue);
    expect(result.data['hint'], contains('may already be billed'));
  });

  test('a content-policy refusal is explained to the agent', () async {
    final (capability, _) = failingWith(
      OpenRouterException(
        'Request blocked by safety filters',
        code: ApiErrorCode.contentPolicy,
      ),
    );

    final result = await capability.execute(call());

    expect(result.error, contains('content policy'));
    expect(
      result.data['error_code'],
      AppErrorCode.providerContentPolicyViolation,
    );
    expect(result.data['retryable'], isFalse);
  });

  test('a non-provider failure still propagates to the kernel', () async {
    final (capability, _) = failingWith(StateError('account switched'));

    await expectLater(capability.execute(call()), throwsStateError);
  });
}

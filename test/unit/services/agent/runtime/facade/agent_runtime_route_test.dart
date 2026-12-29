// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show Conversation;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/facade/agent_runtime_facade_impl.dart';

const _model = UnifiedModel(
  id: 'test/model',
  name: 'Test',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
);
const _imageModel = UnifiedModel(
  id: 'test/image',
  name: 'Image',
  provider: ApiProviderType.openRouter,
  supportsTools: true,
  supportsImageGeneration: true,
);

ModelCapabilityProfile _profile(bool tools) => ModelCapabilityProfile(
  supportsTools: tools,
  supportsServerWebSearch: tools,
  supportsVision: false,
  replayKind: ProviderReplayKind.none,
  contextLength: 8192,
  cacheRoute: PromptCacheRoute.none,
);

Conversation _conversation({
  ConversationKind kind = ConversationKind.local,
  bool agentic = false,
}) => Conversation(
  id: 1,
  title: 'Test',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  isBookmarked: false,
  isAgentic: agentic,
  kind: kind,
  localRevision: 1,
  pendingSync: false,
  isDeleted: false,
);

void main() {
  test('relay route takes precedence over the model', () {
    expect(
      selectAgentRuntimeRoute(
        conversation: _conversation(kind: ConversationKind.hermesRelay),
        model: _imageModel,
        profile: () => throw StateError('relay must not inspect the model'),
      ),
      RuntimeRoute.hermesRelay,
    );
  });

  test('image generation keeps its existing route', () {
    expect(
      selectAgentRuntimeRoute(
        conversation: _conversation(),
        model: _imageModel,
        profile: () => _profile(true),
      ),
      RuntimeRoute.imageGenerationLegacy,
    );
  });

  test('installed tool surface chooses agent or plain runtime', () {
    expect(
      selectAgentRuntimeRoute(
        conversation: _conversation(),
        model: _model,
        profile: () => _profile(true),
      ),
      RuntimeRoute.v2Agent,
    );
    expect(
      selectAgentRuntimeRoute(
        conversation: _conversation(),
        model: _model,
        profile: () => _profile(false),
      ),
      RuntimeRoute.v2Plain,
    );
  });
}

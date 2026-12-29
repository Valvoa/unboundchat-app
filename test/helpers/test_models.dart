// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';

/// Pre-built UnifiedModel instances for widget tests.
///
/// These avoid needing live API calls to populate the model list.
/// Covers the three main providers (OpenRouter, OpenAI, Google).

const testModelGpt4o = UnifiedModel(
  id: 'openai/gpt-4o',
  name: 'GPT-4o',
  provider: ApiProviderType.openRouter,
  contextLength: 128000,
  supportsVision: true,
  supportsReasoning: false,
  supportsAudio: true,
  supportsTools: true,
  supportsZdr: false,
);

const testModelClaude35 = UnifiedModel(
  id: 'anthropic/claude-3.5-sonnet',
  name: 'Claude 3.5 Sonnet',
  provider: ApiProviderType.openRouter,
  contextLength: 200000,
  supportsVision: true,
  supportsReasoning: false,
  supportsAudio: false,
  supportsTools: true,
  supportsZdr: true,
);

const testModelGeminiFree = UnifiedModel(
  id: 'google/gemini-2.0-flash-exp:free',
  name: 'Gemini 2.0 Flash (Free)',
  provider: ApiProviderType.openRouter,
  contextLength: 1048576,
  supportsVision: true,
  supportsReasoning: false,
  supportsAudio: true,
  supportsTools: true,
  supportsZdr: false,
);

const testModelOpenAI = UnifiedModel(
  id: 'gpt-4o',
  name: 'GPT-4o (Direct)',
  provider: ApiProviderType.openAi,
  contextLength: 128000,
  supportsVision: true,
  supportsReasoning: false,
  supportsAudio: true,
  supportsTools: true,
  supportsZdr: false,
);

const testModelGemini = UnifiedModel(
  id: 'gemini-2.0-flash',
  name: 'Gemini 2.0 Flash',
  provider: ApiProviderType.google,
  contextLength: 1048576,
  supportsVision: true,
  supportsReasoning: false,
  supportsAudio: true,
  supportsTools: true,
  supportsZdr: false,
);

const testModelReasoning = UnifiedModel(
  id: 'openai/o3-mini',
  name: 'o3-mini',
  provider: ApiProviderType.openRouter,
  contextLength: 128000,
  supportsVision: false,
  supportsReasoning: true,
  supportsAudio: false,
  supportsTools: false,
  supportsZdr: false,
);

/// All test models, sorted by name (matches production behavior).
final testModels = [
  testModelClaude35,
  testModelGeminiFree,
  testModelGemini,
  testModelGpt4o,
  testModelOpenAI,
  testModelReasoning,
];

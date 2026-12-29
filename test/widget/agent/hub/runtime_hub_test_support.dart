// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_store.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../../helpers/test_provider_overrides.dart';

/// Records what the hub asked the proposal source to do.
class FakeProposalSource implements RuntimeHubProposalSource {
  FakeProposalSource(this.receipts, {this.approveError});

  final List<LearningReceipt> receipts;
  final Object? approveError;
  final approved = <String>[];
  final discarded = <String>[];

  @override
  Stream<List<LearningReceipt>> watchPending() => Stream.value(receipts);

  @override
  Future<void> approve(LearningReceipt receipt, LearningAction action) async {
    if (approveError != null) throw approveError!;
    approved.add(receipt.jobUuid);
  }

  @override
  Future<void> discard(LearningReceipt receipt, LearningAction action) async {
    discarded.add(receipt.jobUuid);
  }
}

final hubPersonalities = [
  _prompt(
    1,
    'Editorial partner',
    'Clarify the decision, surface evidence, and keep the prose crisp.',
    icon: 'sparkles',
    model: 'openRouter:anthropic/claude-3.5-sonnet',
  ),
  _prompt(
    2,
    'Concise',
    'Answer in as few words as possible. Skip preamble and caveats.',
    builtInKey: 'concise',
    isDefault: true,
  ),
  _prompt(
    3,
    'Coach',
    'Encouraging and practical. Ask one good question at a time.',
    builtInKey: 'coach',
  ),
  _prompt(
    4,
    'Professional',
    'Formal, precise and courteous. Suited to work email and reports.',
    builtInKey: 'professional',
  ),
  _prompt(
    5,
    'Tutor',
    'Teaches step by step and checks understanding before moving on.',
    builtInKey: 'tutor',
  ),
];

SystemPrompt _prompt(
  int id,
  String name,
  String content, {
  String? builtInKey,
  String? icon,
  String? model,
  bool isDefault = false,
}) => SystemPrompt(
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
  id: id,
  name: name,
  content: content,
  icon: icon,
  isDefault: isDefault,
  isBuiltIn: builtInKey != null,
  builtInKey: builtInKey,
  defaultModelKey: model,
  createdAt: DateTime.utc(2026, 7, 13, 12),
  updatedAt: DateTime.utc(2026, 7, 13, 12),
);

SkillPackage hubSkill(
  String name,
  String description, {
  String? category,
  SkillProvenance provenance = SkillProvenance.bundled,
  SkillState state = SkillState.active,
  bool pinned = false,
  Map<String, SkillFile> files = const {},
  int uses = 0,
}) => SkillPackage(
  name: name,
  category: category,
  frontmatter: {'name': name, 'description': description},
  body:
      '# ${name.replaceAll('-', ' ')}\n\n'
      'Use this skill when the user asks for it.\n\n'
      '## Steps\n\n'
      '1. Clarify the goal in one sentence.\n'
      '2. Gather sources with `web_search`, then read the best ones.\n'
      '3. Write the result to `/chat/brief.md`.\n',
  files: files,
  provenance: provenance,
  state: state,
  pinned: pinned,
  useCount: uses,
  updatedAt: DateTime.utc(2026, 9, 21, 9),
);

final hubSkills = [
  hubSkill(
    'deep-research',
    'Plan, search and read widely, then write a cited report in /chat.',
    category: 'research',
    pinned: true,
    uses: 14,
    files: const {
      'references/citation-ledger.md': SkillFile(
        content: 'Keep one row per source.\n',
        kind: SkillFileKind.references,
      ),
      'scripts/ledger.js': SkillFile(
        content: 'console.log("ledger");\n',
        kind: SkillFileKind.scripts,
      ),
    },
  ),
  hubSkill(
    'web-research',
    'Answer a question from a few trustworthy pages, with sources.',
    category: 'research',
    uses: 31,
  ),
  hubSkill(
    'split-flat-hunt',
    'Search Split listings under budget, rank them and draft one message.',
    provenance: SkillProvenance.agent,
    uses: 3,
  ),
  hubSkill(
    'weekly-review-planning',
    'Turn last week’s notes into a short plan for the week ahead.',
    category: 'productivity',
    provenance: SkillProvenance.agent,
    state: SkillState.stale,
  ),
  hubSkill(
    'tracker',
    'Log meals, expenses or workouts to CSV files in Home.',
    category: 'productivity',
  ),
  hubSkill(
    'invoice-follow-up',
    'Chase unpaid invoices politely, in my tone.',
    provenance: SkillProvenance.user,
    uses: 6,
  ),
  hubSkill(
    'brand-voice',
    'House style for the studio newsletter.',
    category: 'creative',
    provenance: SkillProvenance.imported,
  ),
  hubSkill(
    'old-sync-debugging',
    'Steps for the retired sync pager.',
    category: 'software-development',
    provenance: SkillProvenance.agent,
    state: SkillState.archived,
  ),
];

final hubMemory = MemoryStoreState(
  memoryEntries: const [
    'Marko’s staging server deploys from the release branch; never push to main directly.',
    'Invoices go out on the 1st; the accountant is Ana (ana@studio.hr).',
    'For flat hunting in Split: budget €900, near the sea, no ground floor.',
    'Memories saved before the October 2026 upgrade are archived in /home/memory-archive.md.',
  ],
  userEntries: const [
    'Lives in Split, Croatia. Prefers metric units and euros.',
    'Writes Flutter and Dart professionally; likes null-safe examples.',
    'Prefers replies without emoji.',
  ],
);

final hubReceipt = LearningReceipt(
  jobUuid: 'job-1',
  conversationId: 7,
  turnRunId: 41,
  status: 'completed',
  createdAt: DateTime.utc(2026, 9, 26, 18),
  actions: [
    LearningAction(
      kind: LearningActionKind.memoryProposalStaged,
      label: 'Staged memory change',
      proposalJson: const MemoryProposal(
        target: 'memory',
        summary: 'Background review memory change',
        operations: [
          {
            'action': 'replace',
            'old_text': 'budget €900',
            'content':
                'For flat hunting in Split: budget €1,000, near the sea, any floor.',
            'matched_entry':
                'For flat hunting in Split: budget €900, near the sea, no ground floor.',
          },
        ],
      ).toJson(),
    ),
  ],
);

const hubArchive = '''# Memory archive

Memories saved before the October 2026 upgrade. Original text is kept here for review.

## preference

### Coffee order
Created: 2026-03-02T08:00:00.000Z
Updated: 2026-03-02T08:00:00.000Z
Scope: global

Summary:
Takes coffee black, no sugar.

Details:
Mentioned while planning the team offsite.

## decision

### Hosting choice
Created: 2026-05-14T10:30:00.000Z
Updated: 2026-05-20T10:30:00.000Z
Scope: global

Summary:
Chose Hetzner over AWS for the side project to keep costs predictable.

Details:
Compared three providers; latency to Zagreb was fine.

### Newsletter cadence
Created: 2026-06-01T09:00:00.000Z
Updated: 2026-06-01T09:00:00.000Z
Scope: global

Summary:
The studio newsletter goes out every second Thursday.

Details:
''';

final hubVersions = [
  SkillVersionInfo(
    versionNumber: 3,
    actor: SkillActor.backgroundReview,
    reason: 'background_review',
    createdAt: DateTime.utc(2026, 9, 21, 9),
  ),
  SkillVersionInfo(
    versionNumber: 2,
    actor: SkillActor.user,
    reason: 'bundled_update',
    createdAt: DateTime.utc(2026, 9, 12, 8),
  ),
  SkillVersionInfo(
    versionNumber: 1,
    actor: SkillActor.user,
    reason: 'import',
    createdAt: DateTime.utc(2026, 9, 1, 8),
  ),
];

const hubSoul = RuntimeSoulDocument(
  text:
      '# Who you are\n\nYou are Marko’s studio assistant: direct, warm, '
      'and allergic to filler.\nYou explain trade-offs before you act.\n',
  revision: 3,
);

/// Overrides that give every hub tab realistic, static content.
List<Override> runtimeHubFixtureOverrides(
  List<Override> base, {
  FakeProposalSource? proposals,
  List<SkillPackage>? skills,
  MemoryStoreState? memory,
  String? archive = hubArchive,
  Stream<String?>? archiveStream,
  RuntimeHubArchiveEraser? archiveEraser,
  List<SystemPrompt>? prompts,
  MemoryRepository? memoryRepository,
  RuntimeSoulDocument soul = hubSoul,
}) {
  final source = proposals ?? FakeProposalSource([hubReceipt]);
  return [
    ...base,
    ...streamOverrides(
      systemPrompts: prompts ?? hubPersonalities,
      settled: true,
    ),
    runtimeSoulDocumentProvider.overrideWith((_) async => soul),
    runtimeHubRetiredPersonaCountProvider.overrideWith((_) => Stream.value(6)),
    runtimeHubSkillsProvider.overrideWith(
      (_) => Stream.value(skills ?? hubSkills),
    ),
    runtimeHubSkillVersionsProvider.overrideWith((_, _) async => hubVersions),
    // With a real repository the hub watches it; otherwise a fixed state.
    if (memoryRepository == null)
      runtimeHubMemoryStateProvider.overrideWith(
        (_) => Stream.value(memory ?? hubMemory),
      ),
    runtimeHubProposalSourceProvider.overrideWithValue(source),
    runtimeHubMemoryArchiveProvider.overrideWith(
      (_) => archiveStream ?? Stream.value(archive),
    ),
    if (archiveEraser != null)
      runtimeHubArchiveEraserProvider.overrideWithValue(archiveEraser),
    if (memoryRepository != null)
      runtimeHubMemoryRepositoryProvider.overrideWithValue(memoryRepository),
    userDisplayNameProvider.overrideWithValue(const AsyncData('Marko')),
    appVersionProvider.overrideWith((_) => Future.value('1.5.141+526')),
    autoUpdateCheckProvider.overrideWith((_) => Future.value()),
    debugProHonoredProvider.overrideWithValue(false),
  ];
}

/// Completes after pending microtasks, for stream-backed providers.
Future<void> settle() => Future<void>.delayed(Duration.zero);

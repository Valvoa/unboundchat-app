// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/database/database_provider.dart';
import '../../../../agent/data/providers/agent_runtime_provider.dart';
import '../../../../agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../agent/data/runtime/agent_runtime_api.dart';
import '../../../../agent/domain/runtime/runtime_route.dart';
import '../../../../agent/domain/skills/skill_model.dart';
import '../../../../models/data/repositories/model_repository.dart';

/// The bundled skill that Deep research preloads.
const runtimeDeepResearchSkill = 'deep-research';

/// A slash command the v2 composer offers before any skill name.
enum RuntimeComposerBuiltin {
  deepResearch('deep-research', null),
  learn('learn', '<topic or URL>'),
  refine('refine', '[focus]'),
  personality('personality', '[name]');

  const RuntimeComposerBuiltin(this.name, this.argsHint);

  /// The command without its slash. Never localized.
  final String name;

  /// Argument syntax shown beside the command. Never localized, like the
  /// Hermes command catalog's hints.
  final String? argsHint;

  /// The typed form, e.g. `/learn`.
  String get literal => '/$name';

  /// Built-in commands win over a skill that happens to share the name, as in
  /// Hermes' command dispatch.
  static RuntimeComposerBuiltin? byName(String name) {
    for (final builtin in values) {
      if (builtin.name == name) return builtin;
    }
    return null;
  }
}

/// One installed skill the composer can offer as `/skill-name`.
class RuntimeComposerSkill {
  /// Creates a skill entry.
  const RuntimeComposerSkill({required this.name, required this.description});

  /// The skill's slash name.
  final String name;

  /// The skill's own one-line description (user or bundled content).
  final String description;

  @override
  bool operator ==(Object other) =>
      other is RuntimeComposerSkill &&
      other.name == name &&
      other.description == description;

  @override
  int get hashCode => Object.hash(name, description);
}

/// What the next v2 send asks for besides its text, chosen from the "+" menu
/// or from the slash-command suggestions and shown as a removable chip.
sealed class RuntimeComposerIntent {
  const RuntimeComposerIntent();
}

/// Deep research: the message is sent with the `deep-research` skill loaded.
final class RuntimeDeepResearchIntent extends RuntimeComposerIntent {
  /// Creates the Deep research intent.
  const RuntimeDeepResearchIntent();

  @override
  bool operator ==(Object other) => other is RuntimeDeepResearchIntent;

  @override
  int get hashCode => runtimeDeepResearchSkill.hashCode;
}

/// A picked skill: the message becomes that skill's instruction.
final class RuntimeSkillIntent extends RuntimeComposerIntent {
  /// Creates an intent for the skill called [skillName].
  const RuntimeSkillIntent(this.skillName);

  /// The picked skill's name.
  final String skillName;

  @override
  bool operator ==(Object other) =>
      other is RuntimeSkillIntent && other.skillName == skillName;

  @override
  int get hashCode => skillName.hashCode;
}

/// The runtime request fields one composer submission resolves to.
class RuntimeComposerSubmission {
  /// Creates a resolved submission.
  const RuntimeComposerSubmission({
    required this.text,
    this.command,
    this.preloadSkills = const [],
  });

  /// The message text the user row carries.
  final String text;

  /// A slash command the runtime handles, if any.
  final RuntimeCommand? command;

  /// Skills loaded before the turn starts, e.g. `deep-research`.
  final List<String> preloadSkills;

  /// Whether this submission asks for more than a plain message.
  bool get hasCommand => command != null || preloadSkills.isNotEmpty;
}

/// `/name` or `/name args`, where the whole draft starts with the command.
final _commandPattern = RegExp(
  r'^/([a-z0-9][a-z0-9_-]{0,63})(?:\s+([\s\S]*))?$',
);

/// Resolves what the user typed plus any chip into runtime request fields.
///
/// A chip wins over a typed command. An unknown `/word` is ordinary text, so a
/// message that merely starts with a path such as `/etc/hosts` is never
/// swallowed. `/learn` needs a topic; without one it is sent as typed.
RuntimeComposerSubmission resolveRuntimeComposerSubmission({
  required String text,
  RuntimeComposerIntent? intent,
  Set<String> knownSkills = const {},
}) {
  switch (intent) {
    case RuntimeDeepResearchIntent():
      return RuntimeComposerSubmission(
        text: text,
        preloadSkills: const [runtimeDeepResearchSkill],
      );
    case RuntimeSkillIntent(:final skillName):
      return RuntimeComposerSubmission(
        text: text,
        command: RuntimeSkillCommand(skillName, text),
      );
    case null:
      break;
  }
  final match = _commandPattern.firstMatch(text.trim());
  if (match == null) return RuntimeComposerSubmission(text: text);
  final name = match.group(1)!;
  final args = (match.group(2) ?? '').trim();
  switch (RuntimeComposerBuiltin.byName(name)) {
    case RuntimeComposerBuiltin.deepResearch:
      return RuntimeComposerSubmission(
        text: args,
        preloadSkills: const [runtimeDeepResearchSkill],
      );
    case RuntimeComposerBuiltin.learn:
      if (args.isEmpty) return RuntimeComposerSubmission(text: text);
      return RuntimeComposerSubmission(
        text: args,
        command: RuntimeLearnCommand(args),
      );
    case RuntimeComposerBuiltin.refine:
      return RuntimeComposerSubmission(
        text: args,
        command: RuntimeRefineCommand(args.isEmpty ? null : args),
      );
    case RuntimeComposerBuiltin.personality:
      return RuntimeComposerSubmission(
        text: args,
        command: RuntimePersonalityCommand(args.isEmpty ? null : args),
      );
    case null:
      if (!knownSkills.contains(name)) {
        return RuntimeComposerSubmission(text: text);
      }
      return RuntimeComposerSubmission(
        text: args,
        command: RuntimeSkillCommand(name, args),
      );
  }
}

/// The chip picked for the next v2 send; cleared once a send is accepted.
final runtimeComposerIntentProvider =
    NotifierProvider<RuntimeComposerIntentNotifier, RuntimeComposerIntent?>(
      RuntimeComposerIntentNotifier.new,
    );

/// Runtime chip selection waiting for an accepted send.
class RuntimeComposerIntentNotifier extends Notifier<RuntimeComposerIntent?> {
  @override
  RuntimeComposerIntent? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  RuntimeComposerIntent? get state => super.state;

  @override
  set state(RuntimeComposerIntent? value) => super.state = value;

  @override
  bool updateShouldNotify(
    RuntimeComposerIntent? previous,
    RuntimeComposerIntent? next,
  ) => !identical(previous, next);
}

/// The plain-path web toggle, offered only for models without tool calling.
final runtimePlainWebSearchProvider =
    NotifierProvider<RuntimePlainWebSearchNotifier, bool>(
      RuntimePlainWebSearchNotifier.new,
    );

/// Web-search toggle for a model without tool calling.
class RuntimePlainWebSearchNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

/// Private chat picked in a new chat before its conversation row exists. The
/// first send stores it as the chat's override.
final runtimePendingPrivateChatProvider =
    NotifierProvider<RuntimePendingPrivateChatNotifier, bool>(
      RuntimePendingPrivateChatNotifier.new,
    );

/// Private-chat preference waiting for a conversation row.
class RuntimePendingPrivateChatNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

/// The runtime route the composer should present for the selected model.
/// Hermes relay chats use their own composer and never build this one.
final runtimeComposerRouteProvider = Provider<RuntimeRoute?>((ref) {
  final model = ref.watch(selectedModelProvider);
  if (model == null) return null;
  return ref
      .watch(agentRuntimeFacadeProvider)
      .routeFor(conversation: null, model: model);
});

/// Whether [route] is one the v2 runtime sends (agent or plain path).
bool isRuntimeV2SendRoute(RuntimeRoute? route) =>
    route == RuntimeRoute.v2Agent || route == RuntimeRoute.v2Plain;

/// Installed, non-archived skills for slash-command suggestions, by name.
///
/// Deep research is listed as its own built-in command, so its skill is not
/// repeated here.
final runtimeComposerSkillsProvider =
    StreamProvider<List<RuntimeComposerSkill>>((ref) {
      final repository = DriftSkillRepository(ref.watch(databaseProvider));
      return repository.watchAll().map(
        (skills) => [
          for (final skill in skills)
            if (skill.state != SkillState.archived &&
                skill.name != runtimeDeepResearchSkill)
              RuntimeComposerSkill(
                name: skill.name,
                description: skill.description,
              ),
        ]..sort((a, b) => a.name.compareTo(b.name)),
      );
    });

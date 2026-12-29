// SPDX-License-Identifier: MIT
import '../contracts/prompt_types.dart';
import '../contracts/turn_types.dart';

/// `/learn [topic or URL]` is a normal live turn (contract §3.18 step 8):
/// the session's user row carries Hermes' learn prompt instead of the typed
/// command, and the turn may edit skills the user owns because the user
/// asked for exactly that.
String learnTurnText(HermesPromptTexts texts, String topicOrUrl) =>
    texts.learnPrompt(topicOrUrl);

/// A copy of [scope] with `userRequestedSkillEdit` set, for `/learn` (the
/// skill planner then lets the foreground agent change user-owned skills).
RuntimeTurnScope withUserRequestedSkillEdit(RuntimeTurnScope scope) =>
    RuntimeTurnScope(
      run: scope.run,
      analytics: scope.analytics,
      trace: scope.trace,
      skillRepository: scope.skillRepository,
      session: scope.session,
      kind: scope.kind,
      model: scope.model,
      workspace: scope.workspace,
      token: scope.token,
      surface: scope.surface,
      skillLedger: scope.skillLedger,
      skillViews: scope.skillViews,
      memoryApplier: scope.memoryApplier,
      trustedUrlFetchHosts: scope.trustedUrlFetchHosts,
      attended: scope.attended,
      skillActor: scope.skillActor,
      userRequestedSkillEdit: true,
      privateChat: scope.privateChat,
      projectId: scope.projectId,
      settings: scope.settings,
      learningJobId: scope.learningJobId,
    );

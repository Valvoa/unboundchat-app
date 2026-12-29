// SPDX-License-Identifier: MIT
part of 'agent_runtime_facade_impl.dart';

extension _RuntimeSkillPreload on AgentRuntimeFacadeImpl {
  Future<List<SessionMessage>> _preloadSkills(
    RuntimeSendRequest request,
    RuntimeTurnScope scope,
    _RuntimeStartReservation start,
  ) async {
    final source = scope.skillRepository ?? skills;
    if (source == null) return const [];
    final repository =
        scope.skillRepository ??
        await start.read<SkillRepository>(
          source.snapshotForScope(projectId: scope.projectId),
        );
    final names = <String>{...request.preloadSkills};
    if (request.command case RuntimeSkillCommand(:final skillName)) {
      names.add(skillName);
    }
    if (names.isEmpty) return const [];
    final rows = <SessionMessage>[];
    for (final name in names) {
      final skill = repository.getPackage(name);
      if (skill == null) continue;
      final viewed = scope.skillViews.view(skill);
      if (viewed['success'] != true) continue;
      start.requireCurrent();
      await repository.recordUse(name);
      start.requireCurrent();
      final command = request.command;
      final args = command is RuntimeSkillCommand && command.skillName == name
          ? command.args
          : '';
      rows.add(
        SessionMessage(
          id: -rows.length - 1,
          sessionId: scope.session.id,
          seq: -rows.length - 1,
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: [
            SessionTextPart(
              'Use the $name skill for this request.\n\n${viewed['content']}'
              '${args.isEmpty ? '' : '\n\nSkill arguments: $args'}',
            ),
          ],
          active: true,
          createdAt: DateTime.now(),
        ),
      );
    }
    return rows;
  }
}

// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

const agentQuestionMetadataKey = 'agentQuestion';
const agentAskUserCapabilityName = 'agent_ask_user';

/// Parks a run for a choice that only the user can make.
class AgentAskUserCapability implements AgentCapabilityExecutor {
  const AgentAskUserCapability(this._runs);

  final AgentRunRepository _runs;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: agentAskUserCapabilityName,
    description: 'Ask one or more blocking questions and wait for the answers.',
    parameters: {
      'type': 'object',
      'properties': {
        'question': {'type': 'string', 'minLength': 1, 'maxLength': 500},
        'questions': {
          'type': 'array',
          'minItems': 1,
          'maxItems': 5,
          'items': {
            'type': 'object',
            'required': ['question'],
            'properties': {
              'question': {'type': 'string', 'minLength': 1, 'maxLength': 500},
              'choices': {
                'type': 'array',
                'maxItems': 4,
                'items': {'type': 'string', 'minLength': 1, 'maxLength': 80},
              },
              'multi_select': {'type': 'boolean'},
              'id': {'type': 'string'},
            },
          },
        },
        'choices': {
          'type': 'array',
          'maxItems': 4,
          'items': {'type': 'string', 'minLength': 1, 'maxLength': 80},
        },
        'multi_select': {'type': 'boolean'},
        'options': {
          'type': 'array',
          'maxItems': 6,
          'items': {'type': 'string', 'minLength': 1, 'maxLength': 80},
        },
        'allow_free_text': {'type': 'boolean'},
      },
      'additionalProperties': false,
    },
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final batch = call.arguments['questions'] as List?;
    if (batch != null &&
        (batch.isEmpty ||
            batch.length > 5 ||
            batch.any(
              (item) =>
                  item is! Map ||
                  item['question'] is! String ||
                  (item['question'] as String).trim().isEmpty,
            ))) {
      return AgentCapabilityResult.failure('Provide 1 to 5 valid questions.');
    }
    final first = batch?.first as Map?;
    final question =
        (first?['question'] ?? call.arguments['question']) as String?;
    if (question == null || question.trim().isEmpty) {
      return AgentCapabilityResult.failure('Provide a question.');
    }
    final options =
        ((first?['choices'] ??
                    call.arguments['choices'] ??
                    call.arguments['options'])
                as List?)
            ?.cast<String>() ??
        const <String>[];
    final allowFreeText = call.arguments['allow_free_text'] as bool? ?? true;
    if (options.isEmpty && !allowFreeText) {
      return AgentCapabilityResult.failure(
        'Provide options or allow free text.',
      );
    }
    // The tool-call id ties a saved answer to the call it was given for, so a
    // later identical question in the same run asks the user again.
    final toolCallId = call.toolCallId;
    String scopeFor(String callKey) =>
        'q-${sha256.convert(utf8.encode('${call.run.id}:$callKey${jsonEncode(call.arguments)}')).toString()}';
    final argumentScope = scopeFor('');
    final scope = toolCallId == null || toolCallId.isEmpty
        ? argumentScope
        : scopeFor('$toolCallId:');
    final run = await _runs.getRun(call.run.id);
    final metadata = _runs.decodeMetadata(run.metadata);
    var previous = metadata[agentQuestionMetadataKey];
    // A question pending across the update to call-keyed scopes was answered
    // under its argument-only scope. Only the strict resume of that paused
    // call adopts the answer, once, re-keyed to this call; any other call
    // asks the user again.
    if (call.resumesPausedCall &&
        scope != argumentScope &&
        previous is Map &&
        previous['scope'] == argumentScope &&
        (previous['answer'] is String || previous['responses'] is List)) {
      previous = {...previous, 'scope': scope};
      await _runs.updateMetadata(
        id: call.run.id,
        update: (current) {
          final saved = current[agentQuestionMetadataKey];
          if (saved is Map && saved['scope'] == argumentScope) {
            current[agentQuestionMetadataKey] = {
              ...Map<String, dynamic>.from(saved),
              'scope': scope,
            };
          }
          return current;
        },
      );
    }
    if (previous is Map &&
        previous['scope'] == scope &&
        previous['answer'] is String) {
      return AgentCapabilityResult.ok({
        'answer': previous['answer'],
        if (previous['chosen_option'] is String)
          'chosen_option': previous['chosen_option'],
        if (batch != null)
          'responses': previous['responses'] is List
              ? previous['responses']
              : [
                  {'question': question, 'answer': previous['answer']},
                ],
      });
    }
    if (previous is Map &&
        previous['scope'] == scope &&
        previous['responses'] is List) {
      return AgentCapabilityResult.ok({'responses': previous['responses']});
    }
    final requestedAt = DateTime.now().toUtc();
    await _runs.updateMetadata(
      id: call.run.id,
      update: (current) {
        final permissions = AgentPermissionState.fromRunMetadata(current)
            .requestConfirmation(
              category: AgentPermissionCategory.workspaceMetadataList,
              capabilityName: agentAskUserCapabilityName,
              requestedAt: requestedAt,
              scope: scope,
            );
        current[agentPermissionsMetadataKey] = permissions.toJson();
        current[agentQuestionMetadataKey] = {
          'question': question,
          'options': options,
          'questions': ?batch,
          if (first?['multi_select'] == true) 'multi_select': true,
          'allow_free_text': allowFreeText,
          'scope': scope,
          'requested_at': requestedAt.toIso8601String(),
        };
        return current;
      },
    );
    return AgentCapabilityResult.ok({
      'status': 'question_pending',
      'scope': scope,
    });
  }
}

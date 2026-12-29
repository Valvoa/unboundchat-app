// SPDX-License-Identifier: MIT
import '../e2e/protocol/protocol.dart';
import '../e2e/agent_profile.dart';
import '../e2e/device_profiles.dart';
import 'hermes_relay_protocol_v3.dart';
import 'hermes_history_import_wire.dart';
import 'hermes_agent_credentials_wire.dart';
import 'hermes_add_code_wire.dart';
import '../e2e/protocol/trusted_add_code.dart';
import '../e2e/protocol/trusted_add_auto_adapter.dart';
import '../e2e/trusted_add_auto_relay.dart';

/// The canonical payload that the protocol client fingerprints when sealing.
Map<String, dynamic> hermesE2eRequestPayload(
  String id,
  String operation,
  Map<String, dynamic> body,
  Map<String, dynamic> scope,
) => {
  'kind': 'app_v3',
  'operation': operation,
  'request_id': id,
  'scope': scope,
  'body': body,
  'preview': null,
};

/// Checks application data before it enters either durable protocol stream.
/// Crypto authentication alone does not authorize a route or a prompt answer.
void validateHermesE2ePayload(
  Map<String, dynamic> p, {
  required String sender,
  required String endpoint,
  required String connector,
  required String binding,
  bool addAutoEnabled = trustedAddAutoEnabled,
}) {
  exact(p, ['kind', 'operation', 'request_id', 'scope', 'body', 'preview']);
  if (p['kind'] != 'app_v3') {
    protocolFail('unsupported_operation');
  }
  if (p['request_id'] != null || p['operation'] != 'agent_profile_v1_result') {
    requireHex(p['request_id'], 16);
  }
  final body = protocolMap(p['body']);
  final outgoing = sender == endpoint;
  if (!outgoing && sender != connector) {
    protocolFail('untrusted_signer');
  }
  if (outgoing) {
    if (p['operation'] == 'agent_profile_v1') {
      if (p['scope'] != null) protocolFail('invalid_shape');
    } else {
      validateHermesE2eScope(protocolMap(p['scope']));
    }
    if (p['preview'] != null) {
      protocolFail('invalid_shape');
    }
  } else if (p['scope'] != null ||
      p['preview'] != null &&
          (p['preview'] is! String ||
              protocolText(p['preview']).length > 1024)) {
    protocolFail('invalid_shape');
  }
  final operation = p['operation'];
  if (operation is String && operation.startsWith('trusted_add_auto_')) {
    const requests = {
      'trusted_add_auto_offer',
      'trusted_add_auto_authorization_get',
      'trusted_add_auto_approve',
      'trusted_add_auto_cancel',
    };
    const responses = {
      'trusted_add_auto_offer_result',
      'trusted_add_auto_authorization_result',
      'trusted_add_auto_approve_result',
      'trusted_add_auto_cancel_result',
      'trusted_add_auto_device_added',
    };
    if (outgoing &&
            (!requests.contains(operation) ||
                !addAutoEnabled &&
                    !{
                      'trusted_add_auto_cancel',
                      'trusted_add_auto_authorization_get',
                    }.contains(operation)) ||
        !outgoing && !responses.contains(operation)) {
      protocolFail('upgrade_required');
    }
    if (p['preview'] != null) protocolFail('invalid_shape');
    TrustedAddAutoAdapter.checkAppBody(operation, body);
    return;
  }

  if (outgoing) {
    switch (operation) {
      case 'device_profile_set':
        exact(body, ['name', 'platform']);
        final local = LocalDeviceProfile(
          body['name'] as String,
          body['platform'] as String,
        );
        if (local.name != body['name']) protocolFail('invalid_shape');
      case 'device_profiles':
        exact(body, []);
      case 'trusted_add_offer':
        exact(body, ['request', 'owner_signature']);
        TrustedAddCode.checkBody('offer-request', protocolMap(body['request']));
        requireHex(body['owner_signature'], 64);
      case 'trusted_add_status':
        exact(body, ['clientActionId', 'pair_id', 'offer_hash']);
        requireHex(body['clientActionId'], 16);
        requireHex(body['pair_id'], 16);
        requireHex(body['offer_hash'], 32);
      case 'trusted_add_approve':
        exact(body, ['clientActionId', 'approval']);
        requireHex(body['clientActionId'], 16);
        exact(body['approval'], ['body', 'signature']);
        TrustedAddCode.checkBody(
          'approve',
          protocolMap(body['approval']['body']),
        );
        requireHex(body['approval']['signature'], 64);
      case 'trusted_add_cancel':
        exact(body, ['clientActionId', 'pair_id', 'reason']);
        requireHex(body['clientActionId'], 16);
        requireHex(body['pair_id'], 16);
        if (!{'user_cancelled', 'sas_mismatch'}.contains(body['reason'])) {
          protocolFail('invalid_shape');
        }
      case 'agent_profile_v1':
        exact(body, ['command']);
        if (body['command'] != 'get') protocolFail('invalid_shape');
      case 'agent_credentials_v1':
        validateAgentCredentialsRequest(body);
      case 'history_import_v1':
        validateHistoryImportRequest(body);
      case 'recovery_discard':
        exact(body, ['conversationId', 'requestId']);
        requireHex(body['requestId'], 32);
        protocolText(body['conversationId']);
      case 'actions':
        _action(body);
      case 'app_ack':
        HermesRelayV3AckRequest.fromJson(_mediaDispositions(body));
      case 'events':
        exact(body, ['query']);
        parseHermesRelayV3Contract('EventsQuery', protocolMap(body['query']));
      case 'conversations':
        exact(body, ['query']);
        parseHermesRelayV3Contract(
          'ConversationListQuery',
          protocolMap(body['query']),
        );
      case 'patch_conversation':
      case 'delete_conversation':
        exact(body, ['conversationId', 'request']);
        HermesRelayV3ConversationAddress.fromJson({
          'channelId': body['request']['channelId'],
          'conversationId': body['conversationId'],
        });
        if (operation == 'patch_conversation') {
          HermesRelayV3PatchConversationRequest.fromJson(body['request']);
        } else {
          HermesRelayV3DeleteConversationRequest.fromJson(body['request']);
        }
      case 'protocol':
        exact(body, ['maxVersion', 'accept']);
        if (body['maxVersion'] != 3 ||
            body['accept'] is! List ||
            (body['accept'] as List).length > 64 ||
            !(body['accept'] as List).every(
              (v) => v is String && RegExp(r'^[a-z0-9_]{1,64}$').hasMatch(v),
            )) {
          protocolFail('invalid_shape');
        }
        if (!addAutoEnabled &&
            (body['accept'] as List).contains(trustedAddAutoCapability)) {
          protocolFail('upgrade_required');
        }
      case 'capability':
        HermesRelayV3CapabilityProfileRequest.fromJson(body);
      case 'media_intent':
        exact(body, ['mediaActionId', 'intent', 'manifest']);
        requireHex(body['mediaActionId'], 16);
        HermesRelayV3MediaUploadIntent.fromJson(body['intent']);
        validateMediaManifest(protocolMap(body['manifest']));
        if (body['manifest']['binding'] != binding ||
            body['manifest']['size'] != body['intent']['size'] ||
            body['manifest']['sha256'] != body['intent']['declaredSha256']) {
          protocolFail('invalid_shape');
        }
      case 'media_status':
        exact(body, ['mediaActionId']);
        requireHex(body['mediaActionId'], 16);
      case 'media_cancel':
        exact(body, ['mediaActionId', 'clientActionId']);
        requireHex(body['mediaActionId'], 16);
        requireHex(body['clientActionId'], 16);
      case 'membership_leave':
        exact(body, ['endpoint']);
        requireHex(body['endpoint'], 16);
        if (body['endpoint'] != endpoint) protocolFail('forbidden');
      case 'membership_leaves':
        exact(body, []);
      case 'membership_prepare':
        exact(body, ['clientActionId', 'expectedEpoch', 'remove', 'pair_id']);
        requireHex(body['clientActionId'], 16);
        requireInteger(body['expectedEpoch'], 1);
        if (body['pair_id'] != null) {
          requireHex(body['pair_id'], 16);
        }
        final remove = body['remove'];
        if (remove is! List ||
            remove.length > 32 ||
            remove.toSet().length != remove.length) {
          protocolFail('invalid_shape');
        }
        for (final id in remove) {
          requireHex(id, 16);
        }
      case 'key_proposal':
        exact(body, ['plan_id', 'proposal']);
        requireHex(body['plan_id'], 16);
        exact(body['proposal'], ['body', 'signature']);
        requireHex(body['proposal']['signature'], 64);
      case 'membership_commit':
        exact(body, ['plan_id', 'list']);
        requireHex(body['plan_id'], 16);
        protocolMap(body['list']);
      case 'membership_cancel':
        exact(body, ['plan_id', 'clientActionId']);
        requireHex(body['plan_id'], 16);
        requireHex(body['clientActionId'], 16);
      case 'pair_offer':
        exact(body, ['clientActionId', 'admin']);
        requireHex(body['clientActionId'], 16);
        if (body['admin'] is! bool) {
          protocolFail('invalid_shape');
        }
      default:
        protocolFail('unsupported_operation');
    }
    final query = protocolMap(body['query'] ?? body);
    for (final key in ['deviceId', 'deviceGeneration', 'capabilityRevision']) {
      if (query.containsKey(key) && query[key] != p['scope'][key]) {
        protocolFail('forbidden');
      }
    }
    return;
  }
  switch (operation) {
    case 'device_profile_set_result':
      exact(body, []);
      if (p['preview'] != null) protocolFail('invalid_shape');
    case 'device_profiles_result':
      parseDeviceProfiles(body);
      if (p['preview'] != null) protocolFail('invalid_shape');
    case 'trusted_add_status_result':
      validateAddCodeOwnerStatus(body);
    case 'agent_profile_v1_result':
      if (p['preview'] != null) protocolFail('invalid_shape');
      AgentProfile.fromJson(body);
    case 'agent_credentials_v1_result':
      if (p['preview'] != null) protocolFail('invalid_shape');
      validateAgentCredentialsResult(body);
    case 'history_import_v1_result':
      validateHistoryImportResult(body);
    case 'recovery_discard_result':
      exact(body, ['requestId', 'state']);
      requireHex(body['requestId'], 32);
      if (!['interrupted', 'settled', 'unknown'].contains(body['state'])) {
        protocolFail('invalid_shape');
      }
    case 'event':
      validateHermesE2eEvent(body, binding);
    case 'events_result':
      final page = _withoutPromptVersions(body);
      HermesRelayV3EventPage.fromJson(page);
      for (final event in body['events']) {
        validateHermesE2eEvent(protocolMap(event), binding);
      }
    case 'conversations_result':
      HermesRelayV3ConversationListPage.fromJson(body);
      for (final d in body['conversations']) {
        if (d['gatewayId'] != binding) {
          protocolFail('forbidden');
        }
      }
    case 'conversation_result':
      HermesRelayV3ConversationDescriptor.fromJson(body);
      if (body['gatewayId'] != binding) {
        protocolFail('forbidden');
      }
    case 'actions_result':
      final normalized = Map<String, dynamic>.from(body);
      if (body['type'] == 'prompt_answer_accepted') {
        requireHex(normalized.remove('promptVersion'), 32);
        HermesRelayV3PromptAnswerAccepted.fromJson(normalized);
      } else if (body['type'] == 'stop_requested') {
        HermesRelayV3StopRequested.fromJson(body);
      } else {
        HermesRelayV3MessageAccepted.fromJson(body);
      }
      if (body['gatewayId'] != binding) {
        protocolFail('forbidden');
      }
    case 'device_scope':
      exact(body, ['endpoint', 'scope']);
      requireHex(body['endpoint'], 16);
      validateHermesE2eScope(protocolMap(body['scope']));
    case 'protocol_result':
      HermesRelayV3ProtocolDescriptor.fromJson(body);
    case 'capability_result':
      HermesRelayV3CapabilityProfile.fromJson(body);
    case 'app_ack_result':
      HermesRelayV3AckResult.fromJson(_mediaDispositions(body));
    case 'live':
      final live = protocolMap(parseCanonical(canonical(body)));
      final event = protocolMap(live['event']);
      final turnId = event['turnId'];
      // Keep ProtocolClient's payload_shape diagnostic for invalid ID values.
      if (turnId != null && !isHermesRelayV3TurnId(turnId)) {
        protocolFail('invalid_shape');
      }
      HermesRelayV3LiveFrame.fromJson(live);
    case 'media_manifest':
      exact(body, ['eventId', 'manifest']);
      validateMediaManifest(protocolMap(body['manifest']));
      if (body['manifest']['binding'] != binding) {
        protocolFail('forbidden');
      }
    case 'media_result':
      final normalized = Map<String, dynamic>.from(body);
      requireHex(normalized['mediaActionId'], 16);
      normalized['mediaActionId'] = _validationUuid;
      if (normalized['mediaId'] != null) {
        requireHex(normalized['mediaId'], 16);
        normalized['mediaId'] = _validationUuid;
      }
      if (normalized['sendIntent'] != null) {
        normalized['sendIntent'] = _mediaAction(
          protocolMap(normalized['sendIntent']),
        );
      }
      HermesRelayV3MediaActionStatus.fromJson(normalized);
    case 'membership_leave_notice':
    case 'membership_leave_result':
      exact(body, ['endpoint']);
      requireHex(body['endpoint'], 16);
    case 'membership_leaves_result':
      exact(body, ['endpoints']);
      if (body['endpoints'] is! List || body['endpoints'].length > 32) {
        protocolFail('invalid_shape');
      }
      for (final id in body['endpoints'] as List) {
        requireHex(id, 16);
      }
      if ((body['endpoints'] as List).toSet().length !=
          body['endpoints'].length) {
        protocolFail('invalid_shape');
      }
    case 'membership_result':
      // Startup snapshots in the connector contain only list. Mutation results
      // additionally carry their immutable plan/action correlation.
      exact(
        body,
        body.containsKey('plan_id')
            ? ['plan_id', 'clientActionId', 'list']
            : ['list'],
      );
      if (body.containsKey('plan_id')) {
        requireHex(body['plan_id'], 16);
        requireHex(body['clientActionId'], 16);
      }
      if (body['list']['body']['binding'] != binding) {
        protocolFail('forbidden');
      }
    case 'membership_plan':
      exact(body, [
        'plan_id',
        'clientActionId',
        'next_epoch',
        'previous',
        'remove',
        'added',
        'proposals',
        'candidate_hash',
        if (body.containsKey('plan_binding')) 'plan_binding',
        if (body.containsKey('add_auto_start')) 'add_auto_start',
      ]);
      if (body.containsKey('add_auto_start')) {
        if (!addAutoEnabled) protocolFail('upgrade_required');
        if (body.containsKey('plan_binding')) protocolFail('invalid_shape');
        TrustedAddAutoAdapter.checkPlanStartMember(body['add_auto_start']);
      }
      if (body['plan_binding'] != null) {
        exact(body['plan_binding'], ['body', 'signature']);
        TrustedAddCode.checkBody(
          'plan-binding',
          protocolMap(body['plan_binding']['body']),
        );
        requireHex(body['plan_binding']['signature'], 64);
      }
      requireHex(body['plan_id'], 16);
      requireHex(body['clientActionId'], 16);
      requireHex(body['previous'], 32);
      requireInteger(body['next_epoch'], 2);
      if (body['remove'] is! List ||
          body['proposals'] is! List ||
          body['remove'].length > 32 ||
          body['proposals'].length > 33) {
        protocolFail('invalid_shape');
      }
    case 'error':
      exact(body, ['code', 'retry_after_ms']);
      if (body['code'] is! String ||
          !RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(body['code'])) {
        protocolFail('invalid_shape');
      }
      if (body['retry_after_ms'] != null) {
        requireInteger(body['retry_after_ms']);
      }
    default:
      protocolFail('unsupported_operation');
  }
}

/// The connector's app registry IDs are distinct from crypto endpoint IDs.
void validateHermesE2eScope(Map<String, dynamic> scope) {
  exact(scope, ['deviceId', 'deviceGeneration', 'capabilityRevision']);
  HermesRelayV3DeviceRegistrationRequest.fromJson({
    'deviceId': scope['deviceId'],
  });
  HermesRelayV3DeviceRegistrationRequest.fromJson({
    'deviceId': scope['deviceGeneration'],
  });
  requireInteger(scope['capabilityRevision']);
}

/// Retains the prompt version in saved content; normalizes only a validation copy.
void validateHermesE2eEvent(Map<String, dynamic> event, String binding) {
  final metadata = protocolMap(event['metadata']);
  if (metadata.containsKey('unfinished')) {
    requireHex(metadata['unfinished'], 32);
    if (event['type'] != 'message_edited' ||
        event['direction'] != 'app_to_hermes' ||
        metadata.containsKey('interrupted')) {
      protocolFail('invalid_shape');
    }
  }
  if (metadata.containsKey('interrupted') &&
      (metadata['interrupted'] != true || event['type'] != 'message_edited')) {
    protocolFail('invalid_shape');
  }
  HermesRelayV3DurableEvent.fromJson(_withoutPromptVersions(event));
  if (event['gatewayId'] != binding) {
    protocolFail('forbidden');
  }
}

Map<String, dynamic> _withoutPromptVersions(Map<String, dynamic> map) {
  final copy = <String, dynamic>{};
  for (final entry in map.entries) {
    final value = entry.value;
    copy[entry.key] = value is Map<String, dynamic>
        ? _withoutPromptVersions(value)
        : value is List
        ? value
              .map(
                (v) =>
                    v is Map<String, dynamic> ? _withoutPromptVersions(v) : v,
              )
              .toList()
        : value;
  }
  if (map.containsKey('contentKind') && map.containsKey('unfinished')) {
    requireHex(copy.remove('unfinished'), 32);
  }
  if (map.containsKey('contentKind') && map.containsKey('interrupted')) {
    if (map['interrupted'] != true) protocolFail('invalid_shape');
    copy.remove('interrupted');
  }
  if (map['contentKind'] == 'prompt') {
    final prompt = protocolMap(copy['prompt']);
    requireHex(prompt.remove('promptVersion'), 32);
  }
  if (map['contentKind'] == 'media') {
    final media = protocolMap(copy['media']);
    requireHex(media['mediaId'], 16);
    media['mediaId'] = _validationUuid;
  }
  return copy;
}

void _action(Map<String, dynamic> action) {
  switch (action['type']) {
    case 'send_text':
      HermesRelayV3SendTextAction.fromJson(action);
    case 'send_reply':
      HermesRelayV3SendReplyAction.fromJson(action);
    case 'stop_run':
      HermesRelayV3StopRunAction.fromJson(action);
    case 'answer_prompt':
      final copy = Map<String, dynamic>.from(action);
      requireHex(copy.remove('promptVersion'), 32);
      if (copy.containsKey('answerText')) {
        final text = copy.remove('answerText');
        if (text is! String ||
            text.isEmpty ||
            text.length > 16384 ||
            text.runes.any((r) => r >= 0xd800 && r <= 0xdfff)) {
          protocolFail('invalid_shape');
        }
      }
      HermesRelayV3AnswerPromptAction.fromJson(copy);
    case 'send_media':
      HermesRelayV3SendMediaAction.fromJson(_mediaAction(action));
    default:
      protocolFail('unsupported_operation');
  }
}

const _validationUuid = '00000000-0000-4000-8000-000000000000';
Map<String, dynamic> _mediaDispositions(Map<String, dynamic> body) => {
  ...body,
  if (body['mediaDispositions'] != null)
    'mediaDispositions': [
      for (final row in body['mediaDispositions'] as List)
        {...protocolMap(row), 'mediaId': _checkedMediaId(row['mediaId'])},
    ],
};

String _checkedMediaId(dynamic id) {
  requireHex(id, 16);
  return _validationUuid;
}

Map<String, dynamic> _mediaAction(Map<String, dynamic> action) {
  requireHex(action['mediaActionId'], 16);
  requireHex(action['mediaId'], 16);
  return {
    ...action,
    'mediaActionId': _validationUuid,
    'mediaId': _validationUuid,
  };
}

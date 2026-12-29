// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_connector_auth_recovery.dart';

void main() {
  const accountUuid = 'c0a80120-4b6a-4f81-ae34-8ed823cf5cc3';

  group('AgentConnectorAuthRecovery', () {
    test('round-trips through run metadata json', () {
      final recovery = AgentConnectorAuthRecovery(
        reason: AgentConnectorAuthBlockedReason.scopeMissing,
        family: AgentConnectorFamily.gmail,
        scopeClass: AgentConnectorScopeClass.write,
        capabilityName: 'agent_connector_execute_gmail_send',
        createdAt: DateTime.utc(2026, 7, 3, 10, 30),
        accountRef: accountUuid,
      );

      final metadata = jsonEncode({
        agentConnectorAuthRecoveryMetadataKey: recovery.toJson(),
      });
      final parsed = AgentConnectorAuthRecovery.fromRunMetadata(
        jsonDecode(metadata) as Map<String, dynamic>,
      );

      expect(parsed, isNotNull);
      expect(parsed!.reason, AgentConnectorAuthBlockedReason.scopeMissing);
      expect(parsed.family, AgentConnectorFamily.gmail);
      expect(parsed.scopeClass, AgentConnectorScopeClass.write);
      expect(parsed.capabilityName, 'agent_connector_execute_gmail_send');
      expect(parsed.createdAt, DateTime.utc(2026, 7, 3, 10, 30));
      expect(parsed.accountRef, accountUuid);
      expect(parsed.hasAccountRef, isTrue);
      expect(parsed.toJson()['account_ref'], accountUuid);
    });

    test('old records omit the reference and retain legacy recovery', () {
      final json = AgentConnectorAuthRecovery(
        reason: AgentConnectorAuthBlockedReason.notConnected,
        family: AgentConnectorFamily.calendar,
        scopeClass: AgentConnectorScopeClass.read,
        capabilityName: 'agent_connector_list_calendar_events',
      ).toJson();

      expect(json.keys.toSet(), {
        'version',
        'reason',
        'family',
        'scope_class',
        'capability_name',
        'created_at',
      });
      for (final value in json.values.whereType<String>()) {
        expect(value, isNot(contains('@')));
        expect(value, isNot(contains('https://')));
      }
      final parsed = AgentConnectorAuthRecovery.tryFromJson(json)!;
      expect(parsed.hasAccountRef, isFalse);
      expect(parsed.accountRef, isNull);
      expect(parsed.toJson(), json);
    });

    test('rejects unknown versions and junk payloads', () {
      expect(AgentConnectorAuthRecovery.tryFromJson(null), isNull);
      expect(AgentConnectorAuthRecovery.tryFromJson('nope'), isNull);
      expect(
        AgentConnectorAuthRecovery.tryFromJson({
          'version': 99,
          'reason': 'not_connected',
          'family': 'gmail',
          'scope_class': 'read',
          'created_at': '2026-07-03T10:30:00Z',
        }),
        isNull,
      );
      expect(
        AgentConnectorAuthRecovery.tryFromJson({
          'version': 1,
          'reason': 'something_else',
          'family': 'gmail',
          'scope_class': 'read',
          'created_at': '2026-07-03T10:30:00Z',
        }),
        isNull,
      );
    });

    test('sanitizes unsafe capability names to null', () {
      final parsed = AgentConnectorAuthRecovery.tryFromJson({
        'version': 1,
        'reason': 'not_connected',
        'family': 'drive',
        'scope_class': 'read',
        'capability_name': 'person@example.test did things',
        'created_at': '2026-07-03T10:30:00Z',
      });
      expect(parsed, isNotNull);
      expect(parsed!.capabilityName, isNull);
    });

    test(
      'malformed explicit references stay unresolved across serialization',
      () {
        for (final malformed in [
          null,
          1,
          '1',
          '',
          'person@example.test',
          'synthetic_account_label',
          List.filled(64, 'a').join(),
          'Bearer synthetic_secret',
          'https://www.googleapis.com/auth/calendar.events',
          [accountUuid],
        ]) {
          final recovery = AgentConnectorAuthRecovery.tryFromJson({
            'version': 1,
            'reason': 'scope_missing',
            'family': 'calendar',
            'scope_class': 'read',
            'created_at': '2026-07-03T10:30:00Z',
            'account_ref': malformed,
          })!;
          expect(recovery.accountRef, isNull);
          expect(recovery.hasAccountRef, isTrue);
          final encoded = recovery.toJson();
          expect(encoded, containsPair('account_ref', null));
          expect(
            AgentConnectorAuthRecovery.tryFromJson(encoded)!.hasAccountRef,
            isTrue,
          );
        }
      },
    );

    group('fromCapabilityResult', () {
      test('builds from structured connector-auth failure data', () {
        final recovery = AgentConnectorAuthRecovery.fromCapabilityResult(
          capabilityName: 'agent_connector_search_gmail',
          data: {
            'status': 'failed',
            ...connectorAuthFailureResultFields(
              reason: AgentConnectorAuthBlockedReason.notConnected,
              family: AgentConnectorFamily.gmail,
              scopeClass: AgentConnectorScopeClass.read,
            ),
            'error': 'No connected Gmail account found.',
          },
        );

        expect(recovery, isNotNull);
        expect(recovery!.reason, AgentConnectorAuthBlockedReason.notConnected);
        expect(recovery.family, AgentConnectorFamily.gmail);
        expect(recovery.scopeClass, AgentConnectorScopeClass.read);
        expect(recovery.capabilityName, 'agent_connector_search_gmail');
        expect(recovery.hasAccountRef, isFalse);
      });

      test('records the actual scope class and failing row UUID', () {
        for (final scopeClass in AgentConnectorScopeClass.values) {
          final fields = connectorAuthFailureResultFields(
            reason: AgentConnectorAuthBlockedReason.scopeMissing,
            family: AgentConnectorFamily.calendar,
            scopeClass: scopeClass,
            accountRef: accountUuid,
          );
          expect(fields, {
            'error_type': 'scope_missing',
            'provider_family': 'calendar',
            'missing_scope_class': scopeClass.jsonName,
            'agent_failure_connector_account_ref': accountUuid,
          });
          final recovery = AgentConnectorAuthRecovery.fromCapabilityResult(
            capabilityName: 'agent_connector_execute_calendar_event_create',
            data: fields,
          )!;
          expect(recovery.accountRef, accountUuid);
          expect(recovery.scopeClass, scopeClass);
        }
      });

      test('drops unsafe result references while preserving recovery', () {
        final fields = connectorAuthFailureResultFields(
          reason: AgentConnectorAuthBlockedReason.scopeMissing,
          family: AgentConnectorFamily.calendar,
          scopeClass: AgentConnectorScopeClass.read,
          accountRef: 'person@example.test',
        );
        expect(
          fields,
          containsPair('agent_failure_connector_account_ref', null),
        );
        final recovery = AgentConnectorAuthRecovery.fromCapabilityResult(
          capabilityName: 'agent_connector_list_calendar_events',
          data: fields,
        )!;
        expect(recovery.accountRef, isNull);
        expect(recovery.hasAccountRef, isTrue);
      });

      test('requires both an auth token and a provider family', () {
        expect(
          AgentConnectorAuthRecovery.fromCapabilityResult(
            capabilityName: 'x',
            data: {
              'error_type': 'transient_network',
              'provider_family': 'gmail',
            },
          ),
          isNull,
          reason: 'non-auth tokens must not produce a recovery',
        );
        expect(
          AgentConnectorAuthRecovery.fromCapabilityResult(
            capabilityName: 'x',
            data: {'error_type': 'not_connected'},
          ),
          isNull,
          reason: 'a missing family must not produce a recovery',
        );
      });
    });

    test('connectorAuthFailureResultFields emits tokens only', () {
      final fields = connectorAuthFailureResultFields(
        reason: AgentConnectorAuthBlockedReason.scopeMissing,
        family: AgentConnectorFamily.drive,
        scopeClass: AgentConnectorScopeClass.write,
      );
      expect(fields, {
        'error_type': 'scope_missing',
        'provider_family': 'drive',
        'missing_scope_class': 'write',
      });
    });
  });
}

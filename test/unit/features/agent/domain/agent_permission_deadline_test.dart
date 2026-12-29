// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

void main() {
  final start = DateTime.utc(2026, 9, 20, 12);
  AgentPermissionRequest request() => AgentPermissionRequest(
    category: AgentPermissionCategory.browserSubmit,
    capabilityName: 'submit',
    requestedAt: start,
  );

  test('request persists an absolute 24 hour deadline and round trips', () {
    final json = request().toJson();
    expect(json['expiresAt'], '2026-09-21T12:00:00.000Z');
    expect(AgentPermissionRequest.tryFromJson(json)!.toJson(), json);
  });

  test('legacy deadline derives from original requestedAt', () {
    final json = request().toJson()..remove('expiresAt');
    expect(
      AgentPermissionRequest.tryFromJson(json)!.toJson()['expiresAt'],
      '2026-09-21T12:00:00.000Z',
    );
  });

  test('reissuing the same request does not slide its deadline', () {
    final first = AgentPermissionState.empty.requestConfirmation(
      category: AgentPermissionCategory.browserSubmit,
      capabilityName: 'submit',
      requestedAt: start,
    );
    final second = first.requestConfirmation(
      category: AgentPermissionCategory.browserSubmit,
      capabilityName: 'submit',
      requestedAt: start.add(const Duration(hours: 23)),
    );
    expect(second.pendingRequests.single.requestedAt, start);
  });

  test('a different request gets its own deadline', () {
    final first = AgentPermissionState.empty.requestConfirmation(
      category: AgentPermissionCategory.browserSubmit,
      capabilityName: 'submit',
      requestedAt: start,
    );
    final next = first.requestConfirmation(
      category: AgentPermissionCategory.browserSubmit,
      capabilityName: 'other',
      requestedAt: DateTime.utc(2026, 9, 20, 13),
    );
    expect(
      next.pendingRequests.single.expiresAt,
      DateTime.utc(2026, 9, 21, 13),
    );
  });

  for (final invalid in [
    null,
    'broken',
    '2026-09-31T12:00:00Z',
    '2026-09-21T12:00:00',
  ]) {
    test('malformed explicit deadline $invalid expires fail closed', () {
      final json = request().toJson()..['expiresAt'] = invalid;
      expect(
        AgentPermissionRequest.tryFromJson(json)!.isExpired(start),
        isTrue,
      );
    });
  }

  test('malformed deadline cannot fall through to default allow', () {
    final state = AgentPermissionState.fromRunMetadata({
      agentPermissionsMetadataKey: {
        'version': 3,
        'pending': [
          {
            'category': AgentPermissionCategory.workspaceContentRead.jsonName,
            'capability': 'read',
            'requestedAt': '2026-09-20T12:00:00.000Z',
            'expiresAt': 'broken',
          },
        ],
      },
    });
    expect(
      state.decisionFor(AgentPermissionCategory.workspaceContentRead),
      AgentPermissionDecision.needsConfirmation,
    );
    expect(state.pendingRequests.single.isExpired(start), isTrue);
  });

  for (final patch in <Map<String, dynamic>>[
    {'lastObservedAt': 'broken'},
    {'remainingAtLastObservation': -1},
    {'remainingAtLastObservation': 86400000001},
    {'backwardJumps': -1},
    {'backwardJumps': 1.5},
  ]) {
    test('corrupt observed clock fails closed: $patch', () {
      final json = request().toJson()..addAll(patch);
      final parsed = AgentPermissionRequest.tryFromJson(json)!;
      expect(parsed.isExpired(start), isTrue);
      final state = AgentPermissionState.fromRunMetadata({
        agentPermissionsMetadataKey: {
          'version': 3,
          'grants': [AgentPermissionCategory.browserSubmit.jsonName],
          'pending': [json],
        },
      });
      expect(
        state.decisionFor(AgentPermissionCategory.browserSubmit),
        AgentPermissionDecision.needsConfirmation,
      );
      expect(state.pendingRequests.single.isExpired(start), isTrue);
    });
  }

  test('legacy observation budget starts at requestedAt, never startup', () {
    final json = request().toJson()
      ..remove('expiresAt')
      ..remove('lastObservedAt')
      ..remove('remainingAtLastObservation')
      ..remove('backwardJumps');
    final observed = AgentPermissionRequest.tryFromJson(
      json,
    )!.observe(DateTime.utc(2026, 9, 21, 11));
    expect(observed.remainingAtLastObservation, const Duration(hours: 1));
    expect(observed.expiresAt, DateTime.utc(2026, 9, 21, 12));
    expect(
      AgentPermissionRequest.tryFromJson(observed.toJson())!.toJson(),
      observed.toJson(),
    );
  });

  test('extended deadline cannot extend the original window', () {
    final json = request().toJson()..['expiresAt'] = '2027-01-01T00:00:00Z';
    expect(
      AgentPermissionRequest.tryFromJson(json)!.toJson()['expiresAt'],
      '2026-09-21T12:00:00.000Z',
    );
  });
}

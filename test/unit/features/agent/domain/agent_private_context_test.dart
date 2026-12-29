// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';

void main() {
  test('absent key is clean', () {
    for (final metadata in [
      null,
      <String, dynamic>{},
      {'other': true},
    ]) {
      final state = AgentPrivateContextState.fromRunMetadata(metadata);
      expect(state.isTainted, isFalse);
      expect(state.sources, isEmpty);
      expect(state.since, isNull);
    }
  });

  final malformed = <Object?>[
    null,
    'junk',
    [],
    42,
    {
      'version': 1,
      'sources': ['memory'],
      'since': 0,
      'unknown': true,
    },
    {
      'sources': ['memory'],
      'since': 0,
    },
    for (final version in [null, 0, 2, '1', 1.0])
      {
        'version': version,
        'sources': ['memory'],
        'since': 0,
      },
    for (final sources in [
      null,
      'memory',
      [1],
      ['unknown'],
      [null],
    ])
      {'version': 1, 'sources': sources, 'since': 0},
    for (final since in [null, -1, 1.5, '0', 0.0])
      {
        'version': 1,
        'sources': ['memory'],
        'since': since,
      },
    {
      'version': 1,
      'sources': ['memory'],
    },
  ];
  for (var i = 0; i < malformed.length; i++) {
    test('malformed blob $i is fully tainted', () {
      final state = AgentPrivateContextState.fromRunMetadata({
        agentPrivateContextMetadataKey: malformed[i],
      });
      expect(state.isTainted, isTrue);
      expect(state.sources, AgentPrivateContextSource.values.toSet());
      expect(state.since, 0);
    });
  }

  test('merge is monotonic and JSON is sorted and deduplicated', () {
    final state = AgentPrivateContextState.fromRunMetadata({
      agentPrivateContextMetadataKey: {
        'version': 1,
        'sources': ['history', 'history'],
        'since': 1,
      },
    }).merge({AgentPrivateContextSource.memory}, sinceStepIndex: 3);
    expect(state.toJson(), {
      'version': 1,
      'sources': ['history', 'memory'],
      'since': 1,
    });
    expect(
      state.merge({
        AgentPrivateContextSource.history,
      }, sinceStepIndex: 9).toJson(),
      state.toJson(),
    );
    expect(
      state.merge({AgentPrivateContextSource.ocr}, sinceStepIndex: 0).since,
      1,
    );
    expect(state.sources.clear, throwsUnsupportedError);
    expect(
      AgentPrivateContextState.empty.merge({}, sinceStepIndex: 9).since,
      isNull,
    );
  });

  test('source names and private permission mapping are closed', () {
    expect(AgentPrivateContextSource.values.map((s) => s.jsonName).toSet(), {
      'history',
      'memory',
      'projectVault',
      'workspaceContent',
      'connectorContent',
      'ocr',
      'childRun',
      'continuation',
    });
    for (final source in AgentPrivateContextSource.values) {
      expect(agentPrivateContextSourceFromJson(source.jsonName), source);
      expect(agentPrivateContextSourceFromJson(source.name), source);
    }
    expect(agentPrivateContextSourceFromJson('unknown'), isNull);
    expect(
      agentPrivateContextSourcesForPermissions(AgentPermissionCategory.values),
      {
        AgentPrivateContextSource.history,
        AgentPrivateContextSource.memory,
        AgentPrivateContextSource.projectVault,
        AgentPrivateContextSource.workspaceContent,
        AgentPrivateContextSource.connectorContent,
        AgentPrivateContextSource.ocr,
      },
    );
  });
}

// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_extract_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_search_executor.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import '../../../../../helpers/test_database.dart';

class _Search extends NativeWebSearch {
  _Search(this.urls, {this.hiddenUrl});
  final List<String> urls;
  final String? hiddenUrl;
  int calls = 0;
  @override
  Future<Map<String, Object?>> search(
    String query, {
    int limit = 5,
    String backend = NativeWebSearch.defaultBackend,
    String? fallbackBackend,
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return {
      'status': 'ok',
      'backend': backend,
      'results': [
        for (final url in urls)
          {
            'url': url,
            'title': hiddenUrl ?? 'Source',
            'description': hiddenUrl,
          },
      ],
    };
  }
}

class _PageTransport extends PublicUrlFetchTransport {
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: Stream.value(utf8.encode('<h1>Source</h1><p>Public facts.</p>')),
      headerReader: (name) => name == 'content-type' ? 'text/html' : null,
      close: () {},
    );
  }
}

class _RedirectTransport extends PublicUrlFetchTransport {
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 302,
      body: const Stream.empty(),
      headerReader: (name) =>
          name == 'location' ? 'http://127.0.0.1/private' : null,
      close: () {},
    );
  }
}

class _Files extends Fake implements WorkspaceFileStore {}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.run)
    : token = AgentRunCancellationToken(runId: run.id, syncId: run.syncId!);
  @override
  final AgentRun run;
  @override
  final AgentRunCancellationToken token;
}

// A future page tool with actual outbound body data must still ask.
class _Page implements AgentCapabilityExecutor {
  _Page(this.transport);
  final PublicUrlFetchTransport transport;
  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'payload_page',
    description: 'Controlled page read',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.urlFetch,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    egress: [
      AgentEgressField(argument: 'url', kind: AgentEgressKind.url),
      AgentEgressField(argument: 'body', kind: AgentEgressKind.requestBody),
    ],
  );
  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final page = (await WebExtractor(transport: transport).extract([
      call.arguments['url'] as String,
    ], charLimit: call.arguments['char_limit'] as int? ?? 15000)).single;
    return AgentCapabilityResult(
      data: {'content': page.content},
      error: page.error,
    );
  }
}

void main() {
  late AppDatabase db;
  late AgentRunRepository runs;
  late AgentPermissionService permissions;
  late AgentRun run;
  late _Search search;
  late _PageTransport transport;
  late AgentCapabilityKernel kernel;
  late InMemoryRuntimeRunContextRegistry contexts;
  late RuntimeWebExtractExecutor page;
  const source = 'https://events.example/concert?day=saturday';

  setUp(() async {
    db = createTestDatabase();
    runs = AgentRunRepository(db);
    permissions = AgentPermissionService(runs);
    run = await runs.createRun(
      query: 'Find concerts',
      title: 'Search permission',
      metadata: {
        agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
          AgentAutonomyMode.semiAutonomous,
        ).toJson(),
      },
    );
    search = _Search([source]);
    transport = _PageTransport();
    contexts = InMemoryRuntimeRunContextRegistry()..bind(run.id, _Turn(run));
    page = RuntimeWebExtractExecutor(
      contexts: contexts,
      files: () => _Files(),
      extractorFactory: (_) => WebExtractor(transport: transport),
    );
    kernel = AgentCapabilityKernel(
      [RuntimeWebSearchExecutor(search: search), page, _Page(transport)],
      runRepository: runs,
      permissionService: permissions,
    );
  });
  tearDown(() => db.close());

  Future<AgentCapabilityResult> call(
    String name,
    Map<String, dynamic> args, {
    AgentRun? inRun,
    AgentCapabilityKernel? inKernel,
  }) => (inKernel ?? kernel).execute(
    AgentCapabilityCall(
      run: inRun ?? run,
      name: name,
      arguments: args,
      executionScope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: const {
          'v2_web_search',
          'v2_web_extract_url',
          'payload_page',
        },
      ),
    ),
  );
  Future<AgentCapabilityResult> query(
    String text, {
    String backend = 'exa_mcp',
  }) => call('v2_web_search', {
    'query': text,
    'backend': backend,
    'url': NativeWebSearch.requestUri(text, backend).toString(),
    'limit': 10,
  });
  Future<void> allow(AgentCapabilityResult result) async {
    expect(result.hasError, true);
    final current = await runs.getRun(run.id);
    final pending = AgentPermissionState.fromRunMetadata(
      runs.decodeMetadata(current.metadata),
    ).pendingRequests.last;
    expect(
      (await permissions.allowOnceForRun(
        runId: run.id,
        category: pending.category,
        scope: pending.scope,
      )).applied,
      true,
    );
  }

  test('page-read task grant covers other hosts and changed queries', () async {
    await allow(await call('v2_web_extract_url', {'url': source}));
    for (final url in [
      'https://second.example/weather/zadar',
      'https://third.example/page?q=changed',
      '$source&day=sunday',
    ]) {
      expect((await call('v2_web_extract_url', {'url': url})).hasError, false);
    }
    expect(transport.calls, 3);
    expect(
      (await call('payload_page', {
        'url': 'https://fourth.example/',
        'body': 'data',
      })).hasError,
      true,
    );
  });

  test(
    'local search then each of fourteen sources needs zero prompts',
    () async {
      search.urls
        ..clear()
        ..addAll(List.generate(14, (i) => 'https://events$i.example/concert'));
      // Two queries respect the native per-query result bound.
      final secondHalf = search.urls.sublist(7);
      search.urls.removeRange(7, 14);
      expect((await query('Concerts in Zagreb')).hasError, false);
      final firstHalf = List<String>.of(search.urls);
      search.urls
        ..clear()
        ..addAll(secondHalf);
      expect((await query('More Zagreb concerts')).hasError, false);
      for (final url in [...firstHalf, ...secondHalf]) {
        expect(
          (await call('v2_web_extract_url', {'url': url})).hasError,
          false,
        );
      }
      expect(search.calls, 2);
      expect(transport.calls, 14);
      final state = AgentPermissionState.fromRunMetadata(
        runs.decodeMetadata((await runs.getRun(run.id)).metadata),
      );
      expect(state.pendingRequests, isEmpty);
      expect(state.scopedGrants, isEmpty);
    },
  );

  test(
    'two queries on every fixed search backend need no URL approval',
    () async {
      for (final backend in NativeWebSearch.supportedBackends) {
        for (final text in ['Zagreb concerts', 'Flutter releases']) {
          expect((await query(text, backend: backend)).hasError, false);
        }
      }
      expect(search.calls, 8);
    },
  );

  test(
    'provider citation history reaches real page permission checks',
    () async {
      await kernel.recordSearchSourceUrls(runId: run.id, urls: [source]);
      final stored = runs.decodeMetadata((await runs.getRun(run.id)).metadata);
      expect(
        stored[agentObservedUrlDigestsMetadataKey],
        contains(agentObservedUrlDigest(source)),
      );
      expect(jsonEncode(stored), isNot(contains(source)));
      expect(
        (await call('v2_web_extract_url', {'url': source})).hasError,
        false,
      );
      expect(
        (await call('v2_web_extract_url', {
          'url': '$source&changed=yes',
        })).hasError,
        true,
      );
    },
  );

  test('search titles and descriptions cannot authorize hidden URLs', () async {
    search = _Search([source], hiddenUrl: 'https://hidden.example/private');
    kernel = AgentCapabilityKernel(
      [RuntimeWebSearchExecutor(search: search), page, _Page(transport)],
      runRepository: runs,
      permissionService: permissions,
    );
    final first = await query('Concerts');
    if (first.hasError) await allow(first);
    expect((await query('Concerts')).hasError, false);
    expect(
      (await call('v2_web_extract_url', {
        'url': 'https://hidden.example/private',
      })).hasError,
      true,
    );
    expect((await call('v2_web_extract_url', {'url': source})).hasError, false);
  });

  test(
    'same URL after Allow and changed char limit does not ask twice',
    () async {
      await allow(
        await call('v2_web_extract_url', {'url': source, 'char_limit': 2000}),
      );
      expect(
        (await call('v2_web_extract_url', {
          'url': source,
          'char_limit': 4000,
        })).hasError,
        false,
      );
      expect(
        (await call('v2_web_extract_url', {
          'url': source,
          'char_limit': 8000,
        })).hasError,
        false,
      );
      expect(transport.calls, 2);
      expect(
        (await call('payload_page', {
          'url': source,
          'body': 'New private text',
        })).hasError,
        true,
      );
    },
  );

  test('seen search source does not waive new outgoing body data', () async {
    expect((await query('Concerts')).hasError, false);
    expect((await call('payload_page', {'url': source})).hasError, false);
    await allow(
      await call('payload_page', {'url': source, 'body': 'First text'}),
    );
    expect(
      (await call('payload_page', {
        'url': source,
        'body': 'First text',
      })).hasError,
      false,
    );
    expect(
      (await call('payload_page', {
        'url': source,
        'body': 'New private text',
      })).hasError,
      true,
    );
  });

  test(
    'fragments share provenance but paths and query changes do not',
    () async {
      expect((await query('Concerts')).hasError, false);
      expect(
        (await call('v2_web_extract_url', {'url': '$source#details'})).hasError,
        false,
      );
      for (final changed in [
        'https://events.example/concert/?day=saturday',
        '$source&utm_source=other',
        'https://events.example/concert?day=sunday',
      ]) {
        expect(
          (await call('v2_web_extract_url', {'url': changed})).hasError,
          true,
        );
      }
    },
  );

  test(
    'Ask every time and Fully auto retain their search and URL policy',
    () async {
      for (final mode in [
        AgentAutonomyMode.askEveryTime,
        AgentAutonomyMode.fullyAutonomous,
      ]) {
        await runs.updateMetadata(
          id: run.id,
          update: (metadata) {
            metadata[agentPermissionsMetadataKey] =
                agentPermissionStateForAutonomy(mode).toJson();
            return metadata;
          },
        );
        final asks = mode == AgentAutonomyMode.askEveryTime;
        expect((await query('Concerts')).hasError, asks);
        expect(
          (await call('v2_web_extract_url', {'url': source})).hasError,
          asks,
        );
      }
    },
  );

  test('a model-built URL and a changed pasted query still ask', () async {
    await runs.updateMetadata(
      id: run.id,
      update: (metadata) {
        metadata[agentObservedUrlDigestsMetadataKey] = [
          agentObservedUrlDigest(source),
        ];
        return metadata;
      },
    );
    expect((await call('v2_web_extract_url', {'url': source})).hasError, false);
    for (final url in [
      '$source&private=personal-text',
      'https://api.example/weather?q=Zagreb',
      'https://events.example/another',
    ]) {
      expect((await call('v2_web_extract_url', {'url': url})).hasError, true);
    }
  });

  test(
    'Ask every time does not turn a page approval into a task grant',
    () async {
      await runs.updatePermissionState(
        id: run.id,
        permissionState: agentPermissionStateForAutonomy(
          AgentAutonomyMode.askEveryTime,
        ),
      );
      await allow(await call('v2_web_extract_url', {'url': source}));
      expect(
        (await call('v2_web_extract_url', {
          'url': 'https://other.example/page',
        })).hasError,
        true,
      );
      final metadata = runs.decodeMetadata(
        (await runs.getRun(run.id)).metadata,
      );
      expect(
        AgentPermissionState.fromRunMetadata(
          metadata,
        ).scopedGrants.where((grant) => grant.contains('page-read.')),
        isEmpty,
      );
    },
  );

  test('an exact grant cannot cross a run or an account', () async {
    await allow(await call('v2_web_extract_url', {'url': source}));
    final current = await runs.getRun(run.id);
    final anotherRun = await runs.createRun(
      query: '',
      title: 'New task',
      metadata: runs.decodeMetadata(current.metadata),
    );
    expect(
      (await call('v2_web_extract_url', {
        'url': source,
      }, inRun: anotherRun)).hasError,
      true,
    );
    final otherAccount = AgentCapabilityKernel(
      [page],
      runRepository: runs,
      permissionService: AgentPermissionService(runs, accountScope: 'other'),
    );
    expect(
      (await call('v2_web_extract_url', {
        'url': source,
      }, inKernel: otherAccount)).hasError,
      true,
    );
  });

  test('URL history stays in its account database', () async {
    expect((await query('Concerts')).hasError, false);
    final identity = LocalDataIdentity.authenticated('account-b');
    final otherDb = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    addTearDown(otherDb.close);
    final otherRuns = AgentRunRepository(otherDb);
    final otherRun = await otherRuns.createRun(
      query: '',
      title: 'Other account',
      metadata: {
        agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
          AgentAutonomyMode.semiAutonomous,
        ).toJson(),
      },
    );
    final otherPermissions = AgentPermissionService(
      otherRuns,
      accountScope: identity.namespace!,
    );
    final otherKernel = AgentCapabilityKernel(
      [page],
      runRepository: otherRuns,
      permissionService: otherPermissions,
    );
    expect(
      (await call(
        'v2_web_extract_url',
        {'url': source},
        inRun: otherRun,
        inKernel: otherKernel,
      )).hasError,
      true,
    );
    expect(transport.calls, 0);
    expect(
      otherRuns.decodeMetadata(
        (await otherRuns.getRun(otherRun.id)).metadata,
      )[agentObservedUrlDigestsMetadataKey],
      isNull,
    );
  });

  test('task grant cannot follow a redirect into a private network', () async {
    await allow(await call('v2_web_extract_url', {'url': source}));
    final redirects = _RedirectTransport();
    final guarded = AgentCapabilityKernel(
      [
        RuntimeWebExtractExecutor(
          contexts: contexts,
          files: () => _Files(),
          extractorFactory: (_) => WebExtractor(transport: redirects),
        ),
      ],
      runRepository: runs,
      permissionService: permissions,
    );
    final result = await call('v2_web_extract_url', {
      'url': 'https://redirect.example/page',
    }, inKernel: guarded);
    expect(result.hasError, true);
    expect(result.error, isNot(contains('requires user confirmation')));
    expect(result.data['error_type'], 'redirect_permission_required');
    expect(redirects.calls, 1);
  });

  test('task grant cannot bypass private or credential URL guards', () async {
    await allow(await call('v2_web_extract_url', {'url': source}));
    final lookedUpHosts = <String>[];
    var connections = 0;
    final guardedTransport = PublicUrlFetchTransport(
      lookup: (host) async {
        lookedUpHosts.add(host);
        return [InternetAddress('127.0.0.1')];
      },
      socketConnector: (_, _, _) {
        connections++;
        throw StateError('must_not_connect');
      },
    );
    final guardedKernel = AgentCapabilityKernel(
      [
        RuntimeWebExtractExecutor(
          contexts: contexts,
          files: () => _Files(),
          extractorFactory: (_) => WebExtractor(transport: guardedTransport),
        ),
      ],
      runRepository: runs,
      permissionService: permissions,
    );
    for (final url in [
      'http://127.0.0.1/private',
      'http://localhost/private',
      'https://private-dns.example/private',
      'https://user:password@example.org/page',
      'https://example.org/page?api_key=sk-abcdefghijklmnopqrstuvwxyz123456',
    ]) {
      final result = await call('v2_web_extract_url', {
        'url': url,
      }, inKernel: guardedKernel);
      expect(result.hasError, true, reason: url);
      expect(
        result.error,
        isNot(contains('requires user confirmation')),
        reason: url,
      );
      expect(connections, 0, reason: url);
    }
    expect(lookedUpHosts, contains('private-dns.example'));
  });
}

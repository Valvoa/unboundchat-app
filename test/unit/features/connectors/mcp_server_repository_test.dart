// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

final class _MemorySecureStorage extends SecureStorageService {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'saves only metadata in preferences and the token in secure storage',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final secure = _MemorySecureStorage();
      final owner = LocalDataIdentity.authenticated('one');
      final repo = McpServerRepository(Future.value(prefs), secure, owner);
      final server = await repo.addServer(
        name: 'Home',
        url: Uri.parse('https://example.test/mcp'),
        bearerToken: 'top-secret-token',
        initialTools: const [
          McpTool(
            name: 'read',
            description: '',
            inputSchema: {},
            readOnlyHint: true,
            destructiveHint: false,
          ),
        ],
      );
      expect(
        prefs.getString(localDataPreferenceKey(owner, 'mcp_servers_v1')),
        isNot(contains('top-secret-token')),
      );
      expect(await repo.bearerToken(server.id), 'top-secret-token');
      expect(repo.cachedTool(server.id, 'read')?.readOnlyHint, isTrue);
      final other = McpServerRepository(
        Future.value(prefs),
        secure,
        LocalDataIdentity.authenticated('two'),
      );
      expect(await other.listServers(), isEmpty);
      await repo.deleteServer(server.id);
      expect(await repo.bearerToken(server.id), isNull);
    },
  );

  test('HTTP is limited to literal private addresses and loopback', () {
    expect(
      McpServerRepository.isAllowedUrl(Uri.parse('http://127.0.0.1/mcp')),
      isTrue,
    );
    expect(
      McpServerRepository.isAllowedUrl(Uri.parse('http://192.168.1.2/mcp')),
      isTrue,
    );
    expect(
      McpServerRepository.isAllowedUrl(Uri.parse('http://example.com/mcp')),
      isFalse,
    );
    expect(
      McpServerRepository.isAllowedUrl(Uri.parse('http://fcevil.com/mcp')),
      isFalse,
    );
    expect(
      McpServerRepository.isAllowedUrl(Uri.parse('https://example.com/mcp')),
      isTrue,
    );
  });

  test('corrupt registry logs a safe type and enables no servers', () async {
    final prefs = await SharedPreferences.getInstance();
    const owner = LocalDataIdentity.guest();
    const raw = '{private-registry-content';
    await prefs.setString(localDataPreferenceKey(owner, 'mcp_servers_v1'), raw);
    final lines = <String>[];
    final logger = AppLogger.instance..installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);
    final repo = McpServerRepository(
      Future.value(prefs),
      _MemorySecureStorage(),
      owner,
    );

    expect(await repo.listServers(), isEmpty);
    expect(
      lines.any(
        (line) => line.contains(
          'event=${LogEvents.storageMcpServerRegistryDegraded.id}',
        ),
      ),
      isTrue,
    );
    expect(lines.join('\n'), isNot(contains(raw)));
  });

  test('cached tool hints expire after one hour', () async {
    final prefs = await SharedPreferences.getInstance();
    var now = DateTime.utc(2026, 9, 27);
    final repo = McpServerRepository(
      Future.value(prefs),
      _MemorySecureStorage(),
      const LocalDataIdentity.guest(),
      clock: () => now,
    );
    final server = await repo.addServer(
      name: 'Local',
      url: Uri.parse('https://example.test/mcp'),
      initialTools: const [
        McpTool(
          name: 'read',
          description: '',
          inputSchema: {},
          readOnlyHint: true,
          destructiveHint: false,
        ),
      ],
    );
    expect(repo.cachedTool(server.id, 'read'), isNotNull);
    now = now.add(const Duration(hours: 1, seconds: 1));
    expect(repo.cachedTool(server.id, 'read'), isNull);
  });
  test(
    'oversized persisted registry is rejected before decoding and retained',
    () async {
      final prefs = await SharedPreferences.getInstance();
      const owner = LocalDataIdentity.guest();
      final key = localDataPreferenceKey(owner, 'mcp_servers_v1');
      final raw = jsonEncode([
        {'enabled': false, 'privateFixture': 'x' * 1024},
      ]);
      await prefs.setString(key, raw);
      final lines = <String>[];
      final logger = AppLogger.instance..installSessionSink(lines.add);
      addTearDown(logger.clearSessionSink);
      var decodes = 0;
      final repo = McpServerRepository(
        Future.value(prefs),
        _MemorySecureStorage(),
        owner,
        registryCodeUnitLimit: raw.length - 1,
        registryDecoder: (_) {
          decodes++;
          throw StateError('Oversized graph must never be allocated');
        },
      );
      final results = await Future.wait([
        repo.listServers(),
        repo.listServers(),
      ]);
      expect(results.every((servers) => servers.isEmpty), isTrue);
      expect(await repo.listServers(), isEmpty);
      expect(decodes, 0);
      expect(prefs.getString(key), raw);
      expect(
        lines.where(
          (line) => line.contains(
            'event=${LogEvents.storageMcpServerRegistryDegraded.id}',
          ),
        ),
        hasLength(1),
      );
      expect(lines.join('\n'), isNot(contains('privateFixture')));
    },
  );
  for (final cached in [false, true]) {
    test(
      'cold-load admits twenty ${cached ? 'full tool-count catalogues' : 'ordinary configurations'}',
      () async {
        final prefs = await SharedPreferences.getInstance();
        const owner = LocalDataIdentity.guest();
        final key = localDataPreferenceKey(owner, 'mcp_servers_v1');
        final tools = cached
            ? [
                for (
                  var index = 0;
                  index < McpHttpClient.defaultMaxCatalogTools;
                  index++
                )
                  McpTool(
                    name: 'tool_$index',
                    description: 'x' * 512,
                    inputSchema: const {'type': 'object'},
                    readOnlyHint: false,
                    destructiveHint: true,
                  ),
              ]
            : const <McpTool>[];
        final original = [
          for (var index = 0; index < McpServerRepository.maxServers; index++)
            McpServer(
              id: '1_$index',
              name: 'Server $index',
              url: Uri.parse('https://server$index.example.test/mcp'),
              enabled: index.isEven,
              addedAt: DateTime.utc(2026),
              toolsFetchedAt: DateTime.utc(2026),
              cachedTools: tools,
            ),
        ];
        final raw = jsonEncode(
          original.map((server) => server.toJson()).toList(),
        );
        await prefs.setString(key, raw);
        var decodes = 0;
        final repo = McpServerRepository(
          Future.value(prefs),
          _MemorySecureStorage(),
          owner,
          // Also qualify inclusive admission at the smaller fixture boundary.
          registryCodeUnitLimit: raw.length,
          registryDecoder: (value) {
            decodes++;
            return jsonDecode(value);
          },
        );
        final loaded = await repo.listServers();
        expect(decodes, 1);
        expect(loaded, hasLength(McpServerRepository.maxServers));
        for (var index = 0; index < loaded.length; index++) {
          expect(loaded[index].enabled, original[index].enabled);
          expect(loaded[index].cachedTools, hasLength(tools.length));
        }
        expect(prefs.getString(key), raw);
      },
    );
  }
  for (final failed in [false, true]) {
    test('disable during ${failed ? 'failed' : 'successful'} discovery revokes '
        'the client and preserves independent registry writes', () async {
      final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => endpoint.close(force: true));
      final listing = Completer<void>();
      final release = Completer<void>();
      endpoint.listen((request) async {
        final rpc = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final method = rpc['method'];
        if (method == 'notifications/initialized') {
          request.response.statusCode = 202;
        } else {
          if (method == 'tools/list') {
            listing.complete();
            await release.future;
          }
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': rpc['id'],
              if (method == 'tools/list' && failed)
                'error': {'code': -1}
              else
                'result': method == 'initialize'
                    ? {
                        'protocolVersion': '2025-06-18',
                        'capabilities': {},
                        'serverInfo': {'name': 'Test', 'version': '1'},
                      }
                    : {'tools': []},
            }),
          );
        }
        await request.response.close();
      });
      final prefs = await SharedPreferences.getInstance();
      const owner = LocalDataIdentity.guest();
      final repo = McpServerRepository(
        Future.value(prefs),
        _MemorySecureStorage(),
        owner,
      );
      final saved = await repo.addServer(
        name: 'Delayed',
        url: Uri.parse('http://127.0.0.1:${endpoint.port}/mcp'),
      );
      final refresh = repo.listTools(saved.id, forceRefresh: true);
      final assertion = expectLater(refresh, throwsA(isA<McpException>()));
      await listing.future;
      final added = repo.addServer(
        name: 'Other',
        url: Uri.parse('https://example.test/mcp'),
      );
      await repo.setEnabled(saved.id, false);
      final other = await added;
      await assertion.timeout(const Duration(seconds: 2));
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect((await repo.getServer(saved.id))!.enabled, isFalse);
      expect(await repo.getServer(other.id), isNotNull);
      final restored = McpServerRepository(
        Future.value(prefs),
        _MemorySecureStorage(),
        owner,
      );
      expect((await restored.getServer(saved.id))!.enabled, isFalse);
      await repo.deleteServer(saved.id);
      expect(await repo.getServer(saved.id), isNull);
      expect(await repo.getServer(other.id), isNotNull);
    });
  }

  test(
    'concurrent registry mutations retain every independent change',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final repo = McpServerRepository(
        Future.value(prefs),
        _MemorySecureStorage(),
        const LocalDataIdentity.guest(),
      );
      final servers = await Future.wait([
        repo.addServer(name: 'One', url: Uri.parse('https://one.test/mcp')),
        repo.addServer(name: 'Two', url: Uri.parse('https://two.test/mcp')),
        repo.addServer(name: 'Three', url: Uri.parse('https://three.test/mcp')),
      ]);
      await Future.wait([
        repo.setEnabled(servers[0].id, false),
        repo.deleteServer(servers[1].id),
        repo.addServer(name: 'Four', url: Uri.parse('https://four.test/mcp')),
      ]);
      final remaining = await repo.listServers();
      expect(remaining.map((server) => server.name), ['One', 'Three', 'Four']);
      expect(remaining.first.enabled, isFalse);
    },
  );

  test(
    'disable while initialize waits prevents a later tool dispatch',
    () async {
      final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => endpoint.close(force: true));
      final initialized = Completer<void>();
      final release = Completer<void>();
      final methods = <String>[];
      endpoint.listen((request) async {
        final rpc = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        methods.add(rpc['method'] as String);
        if (rpc['method'] == 'initialize') {
          initialized.complete();
          await release.future;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': rpc['id'],
              'result': {
                'protocolVersion': '2025-06-18',
                'capabilities': {},
                'serverInfo': {'name': 'Test', 'version': '1'},
              },
            }),
          );
        }
        await request.response.close();
      });
      final repo = McpServerRepository(
        SharedPreferences.getInstance(),
        _MemorySecureStorage(),
        const LocalDataIdentity.guest(),
      );
      final saved = await repo.addServer(
        name: 'Delayed',
        url: Uri.parse('http://127.0.0.1:${endpoint.port}/mcp'),
      );
      final call = repo.callTool(saved.id, 'side-effect', {});
      final assertion = expectLater(call, throwsA(isA<McpException>()));
      await initialized.future;
      await repo.setEnabled(saved.id, false);
      await assertion.timeout(const Duration(seconds: 2));
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(methods, ['initialize']);
    },
  );
  for (final enabled in [false, true]) {
    test(
      'unsafe persisted catalogue is discarded while enabled=$enabled is preserved',
      () async {
        final prefs = await SharedPreferences.getInstance();
        const owner = LocalDataIdentity.guest();
        final key = localDataPreferenceKey(owner, 'mcp_servers_v1');
        await prefs.setString(
          key,
          jsonEncode([
            McpServer(
              id: '1_1',
              name: 'Saved',
              url: Uri.parse('https://example.test/mcp'),
              enabled: enabled,
              addedAt: DateTime.utc(2026),
              toolsFetchedAt: DateTime.utc(2026),
              cachedTools: [
                McpTool(
                  name: 'large',
                  description:
                      'x' * (McpHttpClient.defaultMaxDescriptionChars + 1),
                  inputSchema: const {},
                  readOnlyHint: true,
                  destructiveHint: false,
                ),
              ],
            ).toJson(),
          ]),
        );
        final repo = McpServerRepository(
          Future.value(prefs),
          _MemorySecureStorage(),
          owner,
        );
        final server = (await repo.listServers()).single;
        expect(server.enabled, enabled);
        expect(server.cachedTools, isEmpty);
        expect(server.toolsFetchedAt, isNull);
        expect(server.toolCountCached, 0);
        expect(server.lastError, 'mcp_protocol_error');
      },
    );
  }
}

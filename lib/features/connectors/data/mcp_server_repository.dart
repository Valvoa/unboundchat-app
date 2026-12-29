// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/mcp/mcp_http_client.dart';
import '../../../services/storage/secure_storage_provider.dart';
import '../../../services/storage/secure_storage_service.dart';

final mcpServerRepositoryProvider = Provider<McpServerRepository>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  return McpServerRepository(
    ref.watch(localDataSharedPreferencesProvider(identity)),
    ref.watch(secureStorageProvider),
    identity,
  );
});

/// A connection probe result safe for settings presentation to display.
final class McpConnectionTestResult {
  const McpConnectionTestResult({required this.tools, this.errorCode});

  final List<McpTool> tools;
  final String? errorCode;
}

/// Device-local remote MCP endpoint. Credentials are never serialized here.
final class McpServer {
  const McpServer({
    required this.id,
    required this.name,
    required this.url,
    required this.enabled,
    required this.addedAt,
    this.toolCountCached = 0,
    this.lastError,
    this.toolsFetchedAt,
    this.cachedTools = const [],
  });

  final String id;
  final String name;
  final Uri url;
  final bool enabled;
  final DateTime addedAt;
  final int toolCountCached;
  final String? lastError;
  final DateTime? toolsFetchedAt;
  final List<McpTool> cachedTools;

  bool get hasPlainHttp => url.scheme == 'http';

  McpServer copyWith({
    bool? enabled,
    int? toolCountCached,
    String? lastError,
    bool clearLastError = false,
    DateTime? toolsFetchedAt,
    List<McpTool>? cachedTools,
  }) => McpServer(
    id: id,
    name: name,
    url: url,
    enabled: enabled ?? this.enabled,
    addedAt: addedAt,
    toolCountCached: toolCountCached ?? this.toolCountCached,
    lastError: clearLastError ? null : lastError ?? this.lastError,
    toolsFetchedAt: toolsFetchedAt ?? this.toolsFetchedAt,
    cachedTools: cachedTools ?? this.cachedTools,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'url': url.toString(),
    'enabled': enabled,
    'addedAt': addedAt.toUtc().toIso8601String(),
    'toolCountCached': toolCountCached,
    if (lastError != null) 'lastError': lastError,
    if (toolsFetchedAt != null)
      'toolsFetchedAt': toolsFetchedAt!.toUtc().toIso8601String(),
    'cachedTools': cachedTools.map((tool) => tool.toJson()).toList(),
  };

  static McpServer? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final id = value['id'];
    final name = value['name'];
    final rawUrl = value['url'];
    final addedAt = DateTime.tryParse(value['addedAt']?.toString() ?? '');
    final url = Uri.tryParse(rawUrl?.toString() ?? '');
    if (id is! String ||
        !RegExp(r'^\d+_\d+$').hasMatch(id) ||
        name is! String ||
        name.isEmpty ||
        name.length > 60 ||
        url == null ||
        addedAt == null ||
        !McpServerRepository.isAllowedUrl(url)) {
      return null;
    }
    final rawTools = value['cachedTools'];
    final tools =
        rawTools is List &&
            rawTools.length <= McpHttpClient.defaultMaxCatalogTools
        ? rawTools
              .whereType<Map<String, dynamic>>()
              .map(McpTool.fromJson)
              .toList(growable: false)
        : const <McpTool>[];
    final safeCatalog =
        McpHttpClient.isSafeCachedCatalog(tools) &&
        (rawTools is! List || rawTools.length == tools.length);
    return McpServer(
      id: id,
      name: name,
      url: url,
      enabled: value['enabled'] == true,
      addedAt: addedAt,
      toolCountCached: safeCatalog ? tools.length : 0,
      lastError: !safeCatalog
          ? AppErrorCode.mcpProtocolError
          : value['lastError'] is String
          ? value['lastError'] as String
          : null,
      toolsFetchedAt: safeCatalog
          ? DateTime.tryParse(value['toolsFetchedAt']?.toString() ?? '')
          : null,
      cachedTools: safeCatalog ? tools : const [],
    );
  }
}

/// Account-scoped registry with secure-storage credentials and a one-hour cache.
final class McpServerRepository {
  McpServerRepository(
    this._preferences,
    this._secureStorage,
    this.identity, {
    DateTime Function()? clock,
    int registryCodeUnitLimit = maxRegistryCodeUnits,
    Object? Function(String)? registryDecoder,
  }) : _clock = clock ?? DateTime.now,
       _registryCodeUnitLimit = registryCodeUnitLimit
           .clamp(0, maxRegistryCodeUnits)
           .toInt(),
       _registryDecoder = registryDecoder ?? jsonDecode;

  static const maxServers = 20;

  /// Bounds cold-load JSON before decoding its object graph.
  /// Tool bounds count encoded JSON bytes; code units cannot exceed those
  /// bytes. The margin covers each server's bounded metadata.
  static const maxRegistryCodeUnits =
      maxServers * (McpHttpClient.defaultMaxCatalogBytes + 16 * 1024);
  static const cacheLifetime = Duration(hours: 1);
  static const _storageKey = 'mcp_servers_v1';

  final Future<SharedPreferences> _preferences;
  final SecureStorageService _secureStorage;
  final LocalDataIdentity identity;
  final DateTime Function() _clock;
  final int _registryCodeUnitLimit;
  final Object? Function(String) _registryDecoder;
  List<McpServer>? _servers;
  Future<List<McpServer>>? _loading;
  Future<void> _mutations = Future.value();
  final _generations = <String, int>{};
  final _revoked = <String>{};
  final _activeClients = <String, Set<McpHttpClient>>{};

  Future<T> _mutate<T>(Future<T> Function() action) {
    final result = Completer<T>();
    _mutations = _mutations.then((_) async {
      try {
        result.complete(await action());
      } catch (error, stack) {
        AppLogger.instance.event(
          LogEvents.storageMcpServerRegistryDegraded,
          fields: {'failureType': LogValue.errorType(error)},
        );
        // The caller receives the failure; later independent writes still run.
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  void _revoke(String id) {
    _revoked.add(id);
    _generations[id] = (_generations[id] ?? 0) + 1;
    for (final client in _activeClients[id] ?? const <McpHttpClient>{}) {
      client.cancel();
    }
  }

  void _checkAuthority(String id, int generation) {
    final current = (_servers ?? const <McpServer>[])
        .where((server) => server.id == id)
        .firstOrNull;
    if (_revoked.contains(id) ||
        current == null ||
        !current.enabled ||
        (_generations[id] ?? 0) != generation) {
      throw const McpException(
        AppErrorCode.agentCapabilityCancelled,
        'MCP server authority was revoked before dispatch.',
      );
    }
  }

  Future<McpHttpClient> _client(
    McpServer server,
    int generation, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final token = await bearerToken(server.id);
    _checkAuthority(server.id, generation);
    final client = McpHttpClient(
      server.url,
      bearerToken: token,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
      beforeSend: () => _checkAuthority(server.id, generation),
    );
    (_activeClients[server.id] ??= {}).add(client);
    return client;
  }

  Future<void> _closeClient(String id, McpHttpClient client) async {
    _activeClients[id]?.remove(client);
    if (_activeClients[id]?.isEmpty == true) _activeClients.remove(id);
    await client.close();
  }

  String get _key => localDataPreferenceKey(identity, _storageKey);
  String _tokenKey(String id) => 'mcp_bearer_v1.$id';

  static bool isAllowedUrl(Uri uri) {
    if (uri.host.isEmpty ||
        uri.toString().length > 2048 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.scheme != 'https' && uri.scheme != 'http') {
      return false;
    }
    if (uri.scheme == 'https') return true;
    final host = uri.host.toLowerCase();
    if (host == 'localhost' || host == '::1') return true;
    final address = InternetAddress.tryParse(host);
    if (address == null) return false;
    final bytes = address.rawAddress;
    if (address.type == InternetAddressType.IPv4) {
      final a = bytes[0];
      final b = bytes[1];
      return a == 10 ||
          a == 127 ||
          a == 192 && b == 168 ||
          a == 172 && b >= 16 && b <= 31 ||
          a == 169 && b == 254;
    }
    return host == '::1' ||
        (bytes[0] & 0xfe) == 0xfc ||
        bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80;
  }

  Future<List<McpServer>> listServers() {
    if (_servers != null) return Future.value(List.unmodifiable(_servers!));
    return _loading ??= _loadServers();
  }

  Future<List<McpServer>> _loadServers() async {
    final prefs = await _preferences;
    final raw = prefs.getString(_key);
    if (raw == null) return List.unmodifiable(_servers = []);
    try {
      // Legacy remote catalogues and restored preferences predate the bounds.
      // Reject before allocating their decoded graph and leave recovery data
      // untouched; neither empty-state publication nor diagnostics rewrite it.
      if (raw.length > _registryCodeUnitLimit) {
        throw const FormatException('MCP registry exceeds supported limits');
      }
      final decoded = _registryDecoder(raw);
      if (decoded is! List) throw const FormatException('Expected MCP list');
      return List.unmodifiable(
        _servers = decoded
            .map(McpServer.fromJson)
            .whereType<McpServer>()
            .take(maxServers)
            .toList(),
      );
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.storageMcpServerRegistryDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      // A corrupt registry is visible as empty and cannot authorize egress.
      return List.unmodifiable(_servers = []);
    }
  }

  Future<McpServer?> getServer(String id) async {
    for (final server in await listServers()) {
      if (server.id == id) return server;
    }
    return null;
  }

  McpTool? cachedTool(String serverId, String toolName) {
    for (final server in _servers ?? const <McpServer>[]) {
      if (server.id != serverId ||
          !server.enabled ||
          server.toolsFetchedAt == null ||
          _clock().difference(server.toolsFetchedAt!) > cacheLifetime) {
        continue;
      }
      for (final tool in server.cachedTools) {
        if (tool.name == toolName) return tool;
      }
    }
    return null;
  }

  String? cachedServerName(String serverId) {
    for (final server in _servers ?? const <McpServer>[]) {
      if (server.id == serverId) return server.name;
    }
    return null;
  }

  Future<McpServer> addServer({
    required String name,
    required Uri url,
    String? bearerToken,
    List<McpTool>? initialTools,
  }) => _mutate(() async {
    if (initialTools != null &&
        !McpHttpClient.isSafeCachedCatalog(initialTools)) {
      throw ArgumentError('MCP catalogue exceeds supported limits');
    }
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > 60 || !isAllowedUrl(url)) {
      throw ArgumentError('Invalid MCP server name or URL');
    }
    final servers = await listServers();
    if (servers.length >= maxServers) {
      throw StateError('MCP server limit reached');
    }
    final random = Random.secure();
    late String id;
    do {
      id = '${_clock().microsecondsSinceEpoch}_${random.nextInt(1 << 32)}';
    } while (servers.any((server) => server.id == id));
    final server = McpServer(
      id: id,
      name: trimmed,
      url: url,
      enabled: true,
      addedAt: _clock(),
      toolCountCached: initialTools?.length ?? 0,
      toolsFetchedAt: initialTools == null ? null : _clock(),
      cachedTools: initialTools ?? const [],
    );
    if (bearerToken != null && bearerToken.isNotEmpty) {
      await _secureStorage.write(_tokenKey(id), bearerToken);
    }
    await _save([...servers, server]);
    return server;
  });

  Future<void> setEnabled(String id, bool enabled) {
    if (!enabled) _revoke(id);
    return _mutate(() async {
      final servers = await listServers();
      if (!servers.any((server) => server.id == id)) {
        throw StateError('MCP server not found');
      }
      await _save([
        for (final server in servers)
          server.id == id ? server.copyWith(enabled: enabled) : server,
      ]);
      if (enabled) _revoked.remove(id);
    });
  }

  Future<void> deleteServer(String id) {
    _revoke(id);
    return _mutate(() async {
      final servers = await listServers();
      await _secureStorage.delete(_tokenKey(id));
      await _save(servers.where((server) => server.id != id).toList());
    });
  }

  Future<String?> bearerToken(String id) => _secureStorage.read(_tokenKey(id));

  Future<McpConnectionTestResult> testConnection(
    Uri url, {
    String? bearerToken,
  }) async {
    if (!isAllowedUrl(url)) {
      return const McpConnectionTestResult(
        tools: [],
        errorCode: AppErrorCode.mcpProtocolError,
      );
    }
    final client = McpHttpClient(url, bearerToken: bearerToken);
    try {
      return McpConnectionTestResult(tools: await client.listTools());
    } on McpException catch (error) {
      AppLogger.instance.event(
        error.outcomeUnknown
            ? LogEvents.apiMcpConnectionTestTimedOut
            : LogEvents.apiMcpConnectionTestDegraded,
        fields: {'errorCode': LogValue.errorCode(error.code)},
      );
      return McpConnectionTestResult(tools: const [], errorCode: error.code);
    } finally {
      await client.close();
    }
  }

  Future<List<McpTool>> listTools(
    String id, {
    bool forceRefresh = false,
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final server = await getServer(id);
    if (server == null || !server.enabled) {
      throw StateError('MCP server disabled');
    }
    if (!forceRefresh &&
        server.toolsFetchedAt != null &&
        _clock().difference(server.toolsFetchedAt!) < cacheLifetime) {
      return server.cachedTools;
    }
    final generation = _generations[id] ?? 0;
    final client = await _client(
      server,
      generation,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
    );
    try {
      final tools = await client.listTools();
      await _updateCatalogue(
        id,
        generation,
        (current) => current.copyWith(
          toolCountCached: tools.length,
          toolsFetchedAt: _clock(),
          cachedTools: tools,
          clearLastError: true,
        ),
      );
      return tools;
    } on McpException catch (error) {
      if (error.code != AppErrorCode.agentCapabilityCancelled) {
        await _updateCatalogue(
          id,
          generation,
          (current) => current.copyWith(lastError: error.code),
        );
      }
      rethrow;
    } finally {
      await _closeClient(id, client);
    }
  }

  Future<Map<String, dynamic>> callTool(
    String serverId,
    String tool,
    Map<String, dynamic> arguments, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    final server = await getServer(serverId);
    if (server == null || !server.enabled) {
      throw StateError('MCP server disabled');
    }
    final generation = _generations[serverId] ?? 0;
    final client = await _client(
      server,
      generation,
      isCancelled: isCancelled,
      cancellationSignal: cancellationSignal,
    );
    try {
      return await client.callTool(tool, arguments);
    } finally {
      await _closeClient(serverId, client);
    }
  }

  Future<void> _updateCatalogue(
    String id,
    int generation,
    McpServer Function(McpServer) update,
  ) => _mutate(() async {
    final servers = await listServers();
    if ((_generations[id] ?? 0) != generation ||
        !servers.any((server) => server.id == id && server.enabled)) {
      return;
    }
    await _save([
      for (final server in servers) server.id == id ? update(server) : server,
    ]);
  });

  Future<void> _save(List<McpServer> servers) async {
    final prefs = await _preferences;
    final success = await prefs.setString(
      _key,
      jsonEncode(servers.map((server) => server.toJson()).toList()),
    );
    if (!success) throw StateError('MCP servers could not be saved');
    _servers = servers;
  }
}

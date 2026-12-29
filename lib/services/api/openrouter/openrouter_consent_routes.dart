// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../privacy/ai_transfer_client_admission.dart';
import '../../privacy/ai_transfer_consent_scope.dart';

/// Resolves public host identities without sending prompts to the catalog.
/// Cached snapshots are finite; new hosts never join an approved request silently.
final class OpenRouterConsentRoutes {
  OpenRouterConsentRoutes(this._dio);
  final Dio _dio;
  final _nativeFiles = <String, bool>{};
  final Map<String, ({DateTime until, List<({String id, String name})> hosts})>
  _cache = {};

  Future<AiTransferRoute> resolve(Map<String, dynamic> body) async {
    final model = body['model'];
    final fallbacks = body['models'];
    if ((model != null && model is! String) ||
        (fallbacks != null && fallbacks is! List)) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final requested = [?model, ...?fallbacks as List?];
    if (requested.isEmpty ||
        requested.length > 10 ||
        requested.any((id) => id is! String || id.isEmpty || id.length > 250)) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    var online = false;
    var automatic = false;
    var nativeFiles = true;
    final allById = <String, ({String id, String name})>{};
    for (final id in requested.cast<String>()) {
      final segments = id.split(':');
      online = online || segments.skip(1).contains('online');
      // Dynamic sorting/search modifiers are not separate catalog entries.
      // Static variants such as :free retain their own endpoint catalog.
      final catalogId = [
        segments.first,
        ...segments
            .skip(1)
            .where(
              (part) =>
                  !const {'online', 'nitro', 'floor', 'exacto'}.contains(part),
            ),
      ].join(':');
      final registry = const {
        'openrouter/auto',
        'openrouter/auto-beta',
        'openrouter/free',
      }.contains(catalogId);
      automatic = automatic || registry;
      for (final host in await _hosts(registry ? '*' : catalogId, registry)) {
        if (allById.containsKey(host.id) &&
            allById[host.id]!.name != host.name) {
          throw const AiTransferAdmissionException(
            AiTransferAdmissionFailure.unavailable,
          );
        }
        allById[host.id] = host;
      }
      nativeFiles =
          nativeFiles && !registry && (_nativeFiles[catalogId] ?? false);
    }
    final allHosts = allById.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final provider = body['provider'];
    if (provider != null && provider is! Map<String, dynamic>) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final only = provider is Map ? provider['only'] : null;
    if (only != null &&
        (only is! List || only.isEmpty || only.any((id) => id is! String))) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final hosts = only is List
        ? allHosts.where((host) => only.contains(host.id)).toList()
        : allHosts;
    final tags = hosts.map((host) => host.id).toSet().toList()..sort();
    if (tags.isEmpty) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final recipients = [
      AiTransferRecipient(id: 'openrouter', name: 'OpenRouter'),
      for (final host in hosts)
        AiTransferRecipient(id: 'openrouter:${host.id}', name: host.name),
    ];
    final binaryFiles = aiTransferPayloadCategories(
      body,
      AiTransferPurpose.chat,
    ).contains(AiTransferData.document);
    String? pdfEngine = binaryFiles
        ? (nativeFiles ? 'native' : 'mistral-ocr')
        : null;
    String? searchEngine = online ? 'auto' : null;
    final plugins = body['plugins'];
    if (plugins is List) {
      for (final plugin in plugins) {
        if (binaryFiles && plugin is Map && plugin['id'] == 'file-parser') {
          final pdf = plugin['pdf'];
          final requestedEngine = pdf is Map ? pdf['engine'] : null;
          if (requestedEngine != null &&
              !const {
                'native',
                'mistral-ocr',
                'cloudflare-ai',
              }.contains(requestedEngine)) {
            throw const AiTransferAdmissionException(
              AiTransferAdmissionFailure.unavailable,
            );
          }
          pdfEngine = requestedEngine as String? ?? pdfEngine;
        }
        if (plugin is Map && plugin['id'] == 'web') {
          searchEngine = plugin['engine'] as String? ?? 'auto';
        }
      }
    }
    if (searchEngine != null && searchEngine != 'native') {
      final searchRecipient = switch (searchEngine) {
        'auto' || 'exa' => ('exa', 'Exa'),
        'firecrawl' => ('firecrawl', 'Firecrawl'),
        'parallel' => ('parallel', 'Parallel'),
        'perplexity' => ('perplexity', 'Perplexity'),
        _ => throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        ),
      };
      recipients.add(
        AiTransferRecipient(id: searchRecipient.$1, name: searchRecipient.$2),
      );
    }
    final serverTools = <Map<String, dynamic>>[];
    final tools = body['tools'];
    if (tools is List) {
      for (final tool in tools) {
        if (tool is! Map ||
            !const {
              'openrouter:web_search',
              'openrouter:web_fetch',
            }.contains(tool['type'])) {
          continue;
        }
        final parameters = tool['parameters'];
        final engine = parameters is Map ? parameters['engine'] : null;
        // Automatic server-tool routing has no finite verified recipient
        // snapshot. Do not reuse model-only approval for that transfer.
        final recipient = switch (engine) {
          'native' when tool['type'] == 'openrouter:web_search' => null,
          'exa' => ('exa', 'Exa'),
          'firecrawl' => ('firecrawl', 'Firecrawl'),
          'parallel' => ('parallel', 'Parallel'),
          'perplexity' => ('perplexity', 'Perplexity'),
          _ => _unresolvedServerTool(),
        };
        serverTools.add(Map<String, dynamic>.from(tool));
        if (recipient != null &&
            !recipients.any((value) => value.id == recipient.$1)) {
          recipients.add(
            AiTransferRecipient(id: recipient.$1, name: recipient.$2),
          );
        }
      }
    }
    if (pdfEngine == 'mistral-ocr') {
      recipients.add(
        AiTransferRecipient(id: 'mistral-ocr', name: 'Mistral OCR'),
      );
    } else if (pdfEngine == 'cloudflare-ai') {
      recipients.add(
        AiTransferRecipient(id: 'cloudflare-ai', name: 'Cloudflare AI'),
      );
    }
    return AiTransferRoute(
      destination: 'openrouter',
      pdfEngine: pdfEngine,
      automaticPdfOcr: binaryFiles && automatic && pdfEngine == 'mistral-ocr',
      recipients: List.unmodifiable(recipients),
      providerTags: List.unmodifiable(tags),
      routingContext: aiTransferRoutingFingerprint({
        'route': 'openrouter',
        'providers': tags,
        'search': searchEngine,
        if (serverTools.isNotEmpty) 'serverTools': serverTools,
        'pdf': pdfEngine,
        if (binaryFiles) 'automaticPdfOcr': automatic,
        'zdr': provider is Map ? provider['zdr'] == true : false,
        'dataCollection': provider is Map ? provider['data_collection'] : null,
      }),
    );
  }

  Never _unresolvedServerTool() {
    const error = AiTransferAdmissionException(
      AiTransferAdmissionFailure.unavailable,
    );
    AppLogger.instance.event(
      LogEvents.apiProviderBlocked,
      fields: {
        'provider': LogValue.token('openrouter'),
        'operation': LogValue.token('server_tool_route'),
        'errorCode': LogValue.errorCode(error.errorCode),
      },
      error: error,
    );
    throw error;
  }

  Future<List<({String id, String name})>> _hosts(
    String model,
    bool registry,
  ) async {
    final cached = _cache[model];
    if (cached != null && cached.until.isAfter(DateTime.now())) {
      return cached.hosts;
    }
    final parts = model.split('/');
    if (!registry && (parts.length != 2 || parts.any((part) => part.isEmpty))) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final path = registry
        ? '/providers'
        : '/models/${Uri.encodeComponent(parts[0])}/${Uri.encodeComponent(parts[1])}/endpoints';
    final response = await _dio.get<Object?>(path);
    final raw = response.data;
    if (raw is! Map<String, dynamic> ||
        utf8.encode(jsonEncode(raw)).length > 524288) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final data = raw['data'];
    final architecture = data is Map ? data['architecture'] : null;
    final modalities = architecture is Map
        ? architecture['input_modalities']
        : null;
    if (!registry) {
      _nativeFiles[model] = modalities is List && modalities.contains('file');
    }
    final entries = registry
        ? data
        : data is Map
        ? data['endpoints']
        : null;
    if (entries is! List || entries.isEmpty || entries.length > 512) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      );
    }
    final names = <String, String>{};
    for (final entry in entries) {
      if (entry is! Map) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        );
      }
      final id = entry[registry ? 'slug' : 'tag'];
      final name = entry[registry ? 'name' : 'provider_name'];
      if (id is! String ||
          name is! String ||
          id.length > 150 ||
          name.length > 200 ||
          !RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._/-]*$').hasMatch(id) ||
          name.trim().isEmpty ||
          name.contains(RegExp(r'[\x00-\x1f\x7f]')) ||
          (names.containsKey(id) && names[id] != name)) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        );
      }
      names[id] = name;
    }
    final hosts =
        names.entries
            .map((entry) => (id: entry.key, name: entry.value))
            .toList()
          ..sort((a, b) => a.id.compareTo(b.id));
    final result = List<({String id, String name})>.unmodifiable(hosts);
    _cache[model] = (
      until: DateTime.now().add(const Duration(minutes: 5)),
      hosts: result,
    );
    return result;
  }
}

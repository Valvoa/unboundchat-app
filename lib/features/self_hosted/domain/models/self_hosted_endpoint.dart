// SPDX-License-Identifier: MIT
import 'dart:io' show InternetAddress, InternetAddressType;

import 'package:uuid/uuid.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';

enum SelfHostedTransportIssue {
  invalidUrl,
  httpsRequiredWithApiKey,
  httpRequiresLocalAddress,
}

class SelfHostedTransportException with LoggableError implements Exception {
  final SelfHostedTransportIssue issue;

  const SelfHostedTransportException(this.issue);

  @override
  String get errorCode => switch (issue) {
    SelfHostedTransportIssue.invalidUrl => AppErrorCode.providerInvalidRequest,
    SelfHostedTransportIssue.httpsRequiredWithApiKey =>
      AppErrorCode.providerInvalidRequest,
    SelfHostedTransportIssue.httpRequiresLocalAddress =>
      AppErrorCode.providerInvalidRequest,
  };

  @override
  Map<String, LogValue> get fields => {'transportIssue': LogValue.name(issue)};

  @override
  String toString() => 'SelfHostedTransportException(${issue.name})';
}

/// A self-hosted LLM server endpoint configuration.
///
/// Each endpoint represents an OpenAI-compatible API server
/// (Ollama, llama.cpp, vLLM, LM Studio, LocalAI, etc.).
class SelfHostedEndpoint {
  final String id;
  final String name;
  final String baseUrl;
  final bool isEnabled;
  final DateTime createdAt;

  /// Opaque configuration revision; contains no URL, credential or permission.
  final String? routingRevision;

  /// Null denotes legacy storage; empty denotes explicitly credential-free.
  /// Nonempty IDs address immutable device-local secure-storage records.
  final String? credentialId;

  const SelfHostedEndpoint({
    required this.id,
    required this.name,
    required this.baseUrl,
    this.isEnabled = true,
    required this.createdAt,
    this.routingRevision,
    this.credentialId,
  });

  factory SelfHostedEndpoint.create({
    required String name,
    required String baseUrl,
  }) {
    return SelfHostedEndpoint(
      id: const Uuid().v4(),
      name: name,
      baseUrl: normalizeBaseUrl(baseUrl),
      isEnabled: true,
      createdAt: DateTime.now(),
      routingRevision: const Uuid().v4(),
    );
  }

  factory SelfHostedEndpoint.fromJson(Map<String, dynamic> json) {
    return SelfHostedEndpoint(
      id: json['id'] as String,
      name: json['name'] as String,
      baseUrl: json['baseUrl'] as String,
      isEnabled: json['isEnabled'] as bool? ?? true,
      createdAt: DateTime.parse(json['createdAt'] as String),
      routingRevision: json['routingRevision'] as String?,
      credentialId: json['credentialId'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'baseUrl': baseUrl,
    'isEnabled': isEnabled,
    'createdAt': createdAt.toIso8601String(),
    if (routingRevision != null) 'routingRevision': routingRevision,
    if (credentialId != null) 'credentialId': credentialId,
  };

  SelfHostedEndpoint copyWith({
    String? name,
    String? baseUrl,
    bool? isEnabled,
    String? routingRevision,
    String? credentialId,
  }) {
    return SelfHostedEndpoint(
      id: id,
      name: name ?? this.name,
      baseUrl: baseUrl != null ? normalizeBaseUrl(baseUrl) : this.baseUrl,
      isEnabled: isEnabled ?? this.isEnabled,
      createdAt: createdAt,
      routingRevision: routingRevision ?? this.routingRevision,
      credentialId: credentialId ?? this.credentialId,
    );
  }

  /// Catalog entries belong to this exact routing configuration.
  ({String url, String? revision}) get catalogConfiguration =>
      (url: baseUrl, revision: routingRevision);

  /// Normalize a base URL: strip trailing slashes.
  static String normalizeBaseUrl(String url) {
    var normalized = url.trim();
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  static SelfHostedTransportIssue? validateTransport(
    String url, {
    required bool hasApiKey,
  }) {
    final uri = Uri.tryParse(normalizeBaseUrl(url));
    if (uri == null ||
        !uri.hasScheme ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return SelfHostedTransportIssue.invalidUrl;
    }
    if (uri.scheme == 'https') return null;
    if (hasApiKey) {
      return SelfHostedTransportIssue.httpsRequiredWithApiKey;
    }
    if (!_isExplicitlyLocalAddress(uri.host)) {
      return SelfHostedTransportIssue.httpRequiresLocalAddress;
    }
    return null;
  }

  static bool hasSameOrigin(String first, String second) {
    final firstUri = Uri.tryParse(normalizeBaseUrl(first));
    final secondUri = Uri.tryParse(normalizeBaseUrl(second));
    if (firstUri == null ||
        secondUri == null ||
        firstUri.host.isEmpty ||
        secondUri.host.isEmpty) {
      return false;
    }
    return firstUri.scheme.toLowerCase() == secondUri.scheme.toLowerCase() &&
        firstUri.host.toLowerCase() == secondUri.host.toLowerCase() &&
        _effectivePort(firstUri) == _effectivePort(secondUri);
  }

  static int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    return switch (uri.scheme.toLowerCase()) {
      'http' => 80,
      'https' => 443,
      _ => 0,
    };
  }

  static bool _isExplicitlyLocalAddress(String host) {
    if (host.toLowerCase() == 'localhost') return true;

    final address = InternetAddress.tryParse(host);
    if (address == null) return false;
    if (address.isLoopback) return true;
    if (address.type != InternetAddressType.IPv4) return false;

    final bytes = address.rawAddress;
    return bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168);
  }

  /// Check if the URL appears to be missing the /v1 path.
  static bool isMissingV1Path(String url) {
    final normalized = normalizeBaseUrl(url);
    final uri = Uri.tryParse(normalized);
    if (uri == null) return false;
    return !uri.path.contains('/v1');
  }

  /// Check if the URL uses localhost/127.0.0.1 (problematic on Android).
  static bool isLocalhostUrl(String url) {
    final uri = Uri.tryParse(normalizeBaseUrl(url));
    if (uri == null) return false;
    return uri.host == 'localhost' || uri.host == '127.0.0.1';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SelfHostedEndpoint &&
          runtimeType == other.runtimeType &&
          id == other.id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() =>
      'SelfHostedEndpoint(id: $id, name: $name, baseUrl: $baseUrl, '
      'isEnabled: $isEnabled)';
}

/// Model from a self-hosted endpoint.
class SelfHostedModel {
  final String id;
  final String endpointId;
  final String endpointName;
  final String ownedBy;

  const SelfHostedModel({
    required this.id,
    required this.endpointId,
    required this.endpointName,
    this.ownedBy = 'self-hosted',
  });

  /// Compound model ID: endpointId/modelId
  String get compoundId => '$endpointId/$id';

  /// Display name derived from model ID.
  String get displayName {
    // Format model ID to human-readable name
    return id
        .replaceAll(':', ' ')
        .replaceAll('-', ' ')
        .replaceAll('_', ' ')
        .split(' ')
        .map(
          (word) => word.isNotEmpty
              ? '${word[0].toUpperCase()}${word.substring(1)}'
              : word,
        )
        .join(' ');
  }

  factory SelfHostedModel.fromJson(
    Map<String, dynamic> json, {
    required String endpointId,
    required String endpointName,
  }) {
    return SelfHostedModel(
      id: json['id'] as String,
      endpointId: endpointId,
      endpointName: endpointName,
      ownedBy: json['owned_by'] as String? ?? 'self-hosted',
    );
  }
}

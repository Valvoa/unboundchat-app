// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Purposes must be disclosed independently; ordinary chat never grants agent use.
enum AiTransferPurpose {
  chat,
  title,
  transcription,
  speech,
  search,
  agent,
  ocr,
}

/// Categories describe transfers without retaining any transferred content.
enum AiTransferData {
  text,
  history,
  instructions,
  image,
  document,
  audio,
  memory,
  toolResult,
}

/// Public recipient identity shown during review and in saved permissions.
/// These fields must never contain credentials or transferred content.
final class AiTransferRecipient {
  AiTransferRecipient({required this.id, required this.name}) {
    if (id.isEmpty ||
        id.length > 512 ||
        name.isEmpty ||
        name.length > 200 ||
        id.contains(RegExp(r'[\x00-\x1f\x7f]')) ||
        name.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      throw ArgumentError('Invalid AI recipient');
    }
  }
  final String id;
  final String name;
  Map<String, String> toJson() => {'id': id, 'name': name};
  factory AiTransferRecipient.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.length != 2 ||
        value['id'] is! String ||
        value['name'] is! String) {
      throw const FormatException('Invalid AI recipient');
    }
    return AiTransferRecipient(
      id: value['id'] as String,
      name: value['name'] as String,
    );
  }
}

/// Exact immutable disclosure scope. The caller supplies a credential-free
/// destination identifier and changes configurationGeneration whenever the
/// recipient policy changes. Routing context is credential-free; a key
/// rotation only fences live client/review authority.
final class AiTransferConsentScope {
  AiTransferConsentScope({
    required this.destination,
    required this.purpose,
    required Set<AiTransferData> data,
    required this.disclosureRevision,
    required this.configurationGeneration,
    this.routingContext = '',
    List<AiTransferRecipient> recipients = const [],
  }) : data = Set.unmodifiable(data),
       recipients = List.unmodifiable(
         [...recipients]..sort((a, b) => a.id.compareTo(b.id)),
       ) {
    if (destination.isEmpty ||
        destination.length > 512 ||
        configurationGeneration.isEmpty ||
        configurationGeneration.length > 128 ||
        routingContext.length > 128 ||
        disclosureRevision < 1 ||
        data.isEmpty ||
        recipients.length > 512 ||
        recipients.map((recipient) => recipient.id).toSet().length !=
            recipients.length) {
      throw ArgumentError('Invalid AI transfer consent scope');
    }
  }

  final String destination;
  final AiTransferPurpose purpose;
  final Set<AiTransferData> data;
  final int disclosureRevision;
  final String configurationGeneration;

  /// Stable digest of disclosed routing choices; never credentials or content.
  final String routingContext;

  /// Exact, finite set of parties approved for this route. Legacy grants have
  /// an empty set and cannot admit an activated routed request.
  final List<AiTransferRecipient> recipients;

  String get recipientFingerprint => sha256
      .convert(
        utf8.encode(
          jsonEncode(
            recipients.map((recipient) => recipient.toJson()).toList(),
          ),
        ),
      )
      .toString();

  /// Minimal descriptive metadata for inspecting and revoking saved grants.
  /// Destination must be a credential-free identifier supplied by configuration.
  Map<String, Object> toJson() => {
    'destination': destination,
    'purpose': purpose.name,
    'data': (data.map((value) => value.name).toList()..sort()),
    'revision': disclosureRevision,
    'configuration': configurationGeneration,
    'routing': routingContext,
    'recipients': recipients.map((recipient) => recipient.toJson()).toList(),
  };

  factory AiTransferConsentScope.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.length < 5 ||
        value.length > 7 ||
        value.keys.any(
          (key) => !const {
            'destination',
            'purpose',
            'data',
            'revision',
            'configuration',
            'routing',
            'recipients',
          }.contains(key),
        ) ||
        (value.containsKey('recipients') && value['recipients'] is! List) ||
        (value.containsKey('routing') && value['routing'] is! String) ||
        value['destination'] is! String ||
        value['purpose'] is! String ||
        value['data'] is! List ||
        value['revision'] is! int ||
        value['configuration'] is! String) {
      throw const FormatException('Invalid consent scope');
    }
    final categories = (value['data'] as List).map((item) {
      if (item is! String) {
        throw const FormatException('Invalid consent category');
      }
      return AiTransferData.values.byName(item);
    }).toList();
    if (categories.toSet().length != categories.length) {
      throw const FormatException('Duplicate consent category');
    }
    return AiTransferConsentScope(
      destination: value['destination'] as String,
      purpose: AiTransferPurpose.values.byName(value['purpose'] as String),
      data: categories.toSet(),
      disclosureRevision: value['revision'] as int,
      configurationGeneration: value['configuration'] as String,
      routingContext: value['routing'] as String? ?? '',
      recipients: (value['recipients'] as List? ?? const [])
          .map(AiTransferRecipient.fromJson)
          .toList(),
    );
  }

  /// Digest binds the complete metadata without retaining transferred content.
  String get fingerprint {
    final categories = data.map((value) => value.name).toList()..sort();
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'ai-transfer-consent-v1',
              destination,
              purpose.name,
              categories,
              disclosureRevision,
              configurationGeneration,
              if (routingContext.isNotEmpty) routingContext,
              if (recipients.isNotEmpty) recipientFingerprint,
            ]),
          ),
        )
        .toString();
  }
}

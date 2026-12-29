// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/people/v1.dart' as google_people;

import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../sync/connector_metadata_sync_models.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';
import 'google_connector_error_mapper.dart';

final googleContactsSearchClientProvider = Provider<GoogleContactsSearchClient>(
  (ref) {
    return GoogleContactsSearchClient(
      ref.watch(googleConnectorClientFactoryProvider),
    );
  },
);

class GoogleContactsSearchClient {
  GoogleContactsSearchClient(this._clientFactory);

  static const _readMask = 'names,emailAddresses,phoneNumbers,metadata';
  static const _contactSources = ['READ_SOURCE_TYPE_CONTACT'];
  static const _personFields =
      'results(person(resourceName,names(displayName,metadata(primary,'
      'sourcePrimary)),emailAddresses(value,type,formattedType,metadata('
      'primary,sourcePrimary)),phoneNumbers(value,canonicalForm,type,'
      'formattedType,metadata(primary,sourcePrimary)),'
      'metadata(deleted,sources(type,id,updateTime))))';

  /// How long the empty-result retry waits for the People search cache to
  /// catch up after a warmup.
  static const _emptyRetryDelay = Duration(milliseconds: 1500);

  final GoogleConnectorClientFactory _clientFactory;

  /// Accounts whose People search cache was warmed this app session.
  /// `people.searchContacts` builds its per-user cache lazily and Google
  /// documents that a warmup request (empty query) must be sent before real
  /// searches return complete results.
  final Set<String> _warmedAccountUuids = {};

  Future<GoogleContactsSearchResult> search(
    GoogleContactsSearchRequest request,
  ) {
    return _mapGoogleContactsErrors(() async {
      final query = normalizeGoogleContactSearchQuery(request.query);
      if (query == null) {
        throw const ConnectorMetadataSyncException(
          ConnectorMetadataSyncErrorType.validation,
        );
      }

      GoogleConnectorAuthorizedApi<google_people.PeopleServiceApi>? authorized;
      try {
        request.cancellationToken.throwIfCancelled();
        authorized = await _clientFactory.peopleApi(
          operations: const [GoogleConnectorOperation.contactsRead],
          mode: GoogleConnectorAuthMode.passive,
          expectedProviderAccountIdHash: request.account.providerAccountIdHash,
          knownGrantedScopes: request.account.grantedScopes,
        );
        request.cancellationToken.throwIfCancelled();

        if (!_warmedAccountUuids.contains(request.account.accountUuid)) {
          await authorized.api.people.searchContacts(
            pageSize: 1,
            query: '',
            readMask: _readMask,
            sources: _contactSources,
          );
          _warmedAccountUuids.add(request.account.accountUuid);
          request.cancellationToken.throwIfCancelled();
        }

        Future<google_people.SearchResponse> runSearch() {
          return authorized!.api.people.searchContacts(
            pageSize: _boundedContactsPageSize(request.maxResults),
            query: query,
            readMask: _readMask,
            sources: _contactSources,
            $fields: _personFields,
          );
        }

        var response = await runSearch();
        request.cancellationToken.throwIfCancelled();
        if (response.results == null || response.results!.isEmpty) {
          // A freshly warmed (or long-idle) search cache can lag; give it a
          // moment and retry once before reporting no matches.
          await Future<void>.delayed(_emptyRetryDelay);
          request.cancellationToken.throwIfCancelled();
          response = await runSearch();
          request.cancellationToken.throwIfCancelled();
        }

        final contacts = <GoogleContactMetadata>[];
        for (final result
            in response.results ?? const <google_people.SearchResult>[]) {
          request.cancellationToken.throwIfCancelled();
          final contact = googleContactMetadataFromApi(result.person);
          if (contact == null) continue;
          contacts.add(contact);
        }

        return GoogleContactsSearchResult(
          contacts: List.unmodifiable(contacts),
          hasMore:
              contacts.length >= _boundedContactsPageSize(request.maxResults),
        );
      } finally {
        authorized?.close();
      }
    });
  }
}

class GoogleContactsSearchRequest {
  const GoogleContactsSearchRequest({
    required this.account,
    required this.query,
    required this.maxResults,
    required this.cancellationToken,
  });

  final ConnectorMetadataSyncAccount account;
  final String query;
  final int maxResults;
  final ConnectorMetadataSyncCancellationToken cancellationToken;
}

class GoogleContactsSearchResult {
  const GoogleContactsSearchResult({
    required this.contacts,
    required this.hasMore,
  });

  final List<GoogleContactMetadata> contacts;
  final bool hasMore;
}

class GoogleContactMetadata {
  const GoogleContactMetadata({
    required this.providerContactId,
    required this.displayName,
    required this.emailAddresses,
    required this.phoneCount,
    this.phoneNumbers = const [],
    this.updatedAt,
    this.sourceTypes = const [],
  });

  final String providerContactId;
  final String displayName;
  final List<String> emailAddresses;
  final int phoneCount;

  /// Bounded, sanitized phone number values (same exposure class as
  /// [emailAddresses]). May be shorter than [phoneCount] when values fail
  /// sanitization or exceed the bound.
  final List<String> phoneNumbers;
  final DateTime? updatedAt;
  final List<String> sourceTypes;

  String? get primaryEmail =>
      emailAddresses.isEmpty ? null : emailAddresses.first;

  ConnectorMetadataSyncItem toSyncItem() {
    return ConnectorMetadataSyncItem(
      kind: ConnectorItemKind.contact,
      providerItemId: providerContactId,
      title: displayName,
      mimeType: 'application/vnd.google.people.contact',
      providerUpdatedAt: updatedAt?.toUtc(),
      stableHashSource:
          '$providerContactId:${emailAddresses.join(',').toLowerCase()}:'
          '${updatedAt?.toUtc().toIso8601String() ?? ''}',
      versionToken: updatedAt?.toUtc().toIso8601String(),
      metadata: {
        'emailAliases': emailAddresses,
        'emailCount': emailAddresses.length,
        if (primaryEmail != null) 'primaryEmail': primaryEmail,
        'phoneCount': phoneCount,
        if (phoneNumbers.isNotEmpty) 'phoneNumbers': phoneNumbers,
        if (updatedAt != null)
          'updatedAt': updatedAt!.toUtc().toIso8601String(),
        if (sourceTypes.isNotEmpty) 'sourceTypes': sourceTypes,
      },
    );
  }
}

GoogleContactMetadata? googleContactMetadataFromApi(
  google_people.Person? person,
) {
  if (person == null || person.metadata?.deleted == true) return null;
  final resourceName = normalizeGoogleContactProviderId(person.resourceName);
  if (resourceName == null) return null;
  final emails = _emailAddresses(person.emailAddresses);
  final phones = _phoneNumbers(person.phoneNumbers);
  // Phone-only contacts are kept (they cannot become email recipients but
  // must still be findable); contacts with neither handle are useless.
  if (emails.isEmpty && phones.isEmpty) return null;
  final displayName =
      _displayName(person.names) ??
      (emails.isEmpty
          ? null
          : emails.first.substring(0, emails.first.indexOf('@')));
  if (displayName == null) return null;
  return GoogleContactMetadata(
    providerContactId: resourceName,
    displayName: displayName,
    emailAddresses: emails,
    phoneCount: _boundedPhoneCount(person.phoneNumbers),
    phoneNumbers: phones,
    updatedAt: _latestSourceUpdate(person.metadata?.sources),
    sourceTypes: _sourceTypes(person.metadata?.sources),
  );
}

String? normalizeGoogleContactSearchQuery(Object? raw, {int maxChars = 128}) {
  if (raw is! String) return null;
  final normalized = _normalizeVisibleText(raw, maxChars: maxChars);
  if (normalized == null || _isBearerLikeSecret(normalized)) return null;
  return normalized;
}

String? normalizeGoogleContactProviderId(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  if (value.isEmpty || value.length > 128) return null;
  if (!RegExp(r'^people/[A-Za-z0-9._~%-]+$').hasMatch(value)) return null;
  return value;
}

String? normalizeGoogleContactEmailAddress(Object? raw) {
  if (raw is! String) return null;
  final normalized = raw
      .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (!_isValidEmailAddress(normalized) ||
      _isBearerLikeSecret(normalized) ||
      normalized.length > 254) {
    return null;
  }
  return normalized;
}

List<String> _emailAddresses(List<google_people.EmailAddress>? raw) {
  if (raw == null || raw.isEmpty) return const [];
  final sorted = [...raw]
    ..sort((a, b) {
      final left = _fieldPriority(a.metadata);
      final right = _fieldPriority(b.metadata);
      if (left != right) return left.compareTo(right);
      return (a.value ?? '').toLowerCase().compareTo(
        (b.value ?? '').toLowerCase(),
      );
    });
  final seen = <String>{};
  final result = <String>[];
  for (final entry in sorted) {
    final email = normalizeGoogleContactEmailAddress(entry.value);
    if (email == null) continue;
    if (!seen.add(email.toLowerCase())) continue;
    result.add(email);
    if (result.length >= 20) break;
  }
  return List.unmodifiable(result);
}

String? _displayName(List<google_people.Name>? names) {
  if (names == null || names.isEmpty) return null;
  final sorted = [...names]
    ..sort((a, b) {
      final left = _fieldPriority(a.metadata);
      final right = _fieldPriority(b.metadata);
      if (left != right) return left.compareTo(right);
      return (a.displayName ?? '').compareTo(b.displayName ?? '');
    });
  for (final name in sorted) {
    final value = _normalizeVisibleText(name.displayName, maxChars: 255);
    if (value != null && !_isBearerLikeSecret(value)) return value;
  }
  return null;
}

int _boundedPhoneCount(List<google_people.PhoneNumber>? raw) {
  if (raw == null || raw.isEmpty) return 0;
  return raw.length > 20 ? 20 : raw.length;
}

List<String> _phoneNumbers(List<google_people.PhoneNumber>? raw) {
  if (raw == null || raw.isEmpty) return const [];
  final sorted = [...raw]
    ..sort((a, b) {
      final left = _fieldPriority(a.metadata);
      final right = _fieldPriority(b.metadata);
      if (left != right) return left.compareTo(right);
      return (a.value ?? '').compareTo(b.value ?? '');
    });
  final seen = <String>{};
  final result = <String>[];
  for (final entry in sorted) {
    final phone = _normalizePhoneNumber(entry.canonicalForm ?? entry.value);
    if (phone == null) continue;
    if (!seen.add(phone.replaceAll(RegExp(r'[^0-9+]'), ''))) continue;
    result.add(phone);
    if (result.length >= 5) break;
  }
  return List.unmodifiable(result);
}

String? _normalizePhoneNumber(String? raw) {
  if (raw == null) return null;
  final normalized = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.isEmpty || normalized.length > 32) return null;
  if (!RegExp(
    r'^[0-9+()\-. #*/ext]+$',
    caseSensitive: false,
  ).hasMatch(normalized)) {
    return null;
  }
  // Require some actual digits, not just punctuation.
  if (RegExp(r'[0-9]').allMatches(normalized).length < 3) return null;
  return normalized;
}

int _fieldPriority(google_people.FieldMetadata? metadata) {
  if (metadata?.primary == true) return 0;
  if (metadata?.sourcePrimary == true) return 1;
  return 2;
}

DateTime? _latestSourceUpdate(List<google_people.Source>? sources) {
  DateTime? latest;
  for (final source in sources ?? const <google_people.Source>[]) {
    final parsed = DateTime.tryParse(source.updateTime ?? '')?.toUtc();
    if (parsed == null) continue;
    if (latest == null || parsed.isAfter(latest)) latest = parsed;
  }
  return latest;
}

List<String> _sourceTypes(List<google_people.Source>? sources) {
  final values = <String>{};
  for (final source in sources ?? const <google_people.Source>[]) {
    final type = _normalizeVisibleText(source.type, maxChars: 64);
    if (type == null) continue;
    values.add(type);
    if (values.length >= 10) break;
  }
  return values.toList(growable: false)..sort();
}

String? _normalizeVisibleText(String? raw, {required int maxChars}) {
  if (raw == null) return null;
  final buffer = StringBuffer();
  var pendingSpace = false;
  for (var i = 0; i < raw.length; i++) {
    final code = raw.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F || code == 0x09 || code == 0x20) {
      if (!pendingSpace) {
        buffer.write(' ');
        pendingSpace = true;
      }
      continue;
    }
    buffer.writeCharCode(code);
    pendingSpace = false;
  }
  var normalized = buffer.toString().trim();
  if (normalized.isEmpty) return null;
  if (normalized.length > maxChars) {
    normalized = normalized.substring(0, maxChars).trim();
  }
  return normalized.isEmpty ? null : normalized;
}

bool _isValidEmailAddress(String value) {
  if (value.isEmpty || value.length > 254) return false;
  if (value.contains('..')) return false;
  if (RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(value)) return false;
  final at = value.indexOf('@');
  if (at <= 0 || at != value.lastIndexOf('@') || at == value.length - 1) {
    return false;
  }
  final local = value.substring(0, at);
  final domain = value.substring(at + 1);
  if (local.length > 64 || domain.length > 253) return false;
  return RegExp(
    r"^[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?(?:\.[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?)+$",
    caseSensitive: false,
  ).hasMatch(value);
}

int _boundedContactsPageSize(int value) {
  if (value < 1) return 1;
  if (value > 30) return 30;
  return value;
}

Future<T> _mapGoogleContactsErrors<T>(Future<T> Function() action) {
  return guardGoogleApiErrors(action);
}

bool _isBearerLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (lower.contains('bearer ') ||
      lower.startsWith('ya29.') ||
      lower.contains('access_token') ||
      lower.contains('refresh_token') ||
      lower.contains('oauth_token')) {
    return true;
  }
  return RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  ).hasMatch(value);
}

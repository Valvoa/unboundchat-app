// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/models/connector_models.dart';
import '../repositories/connector_metadata_repository.dart';
import '../sync/connector_metadata_item_upserter.dart';
import '../sync/connector_metadata_sync_models.dart';
import 'google_connector_contacts_search_client.dart';

final googleContactRecipientResolverProvider =
    Provider<GoogleContactRecipientResolver>((ref) {
      return GoogleContactRecipientResolver(
        metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
        metadataItemUpserter: ref.watch(connectorMetadataItemUpserterProvider),
        contactsSearchClient: ref.watch(googleContactsSearchClientProvider),
      );
    });

class GoogleContactRecipientResolver {
  const GoogleContactRecipientResolver({
    required ConnectorMetadataRepository metadataRepository,
    required ConnectorMetadataItemUpserter metadataItemUpserter,
    required GoogleContactsSearchClient contactsSearchClient,
  }) : _metadataRepository = metadataRepository,
       _metadataItemUpserter = metadataItemUpserter,
       _contactsSearchClient = contactsSearchClient;

  final ConnectorMetadataRepository _metadataRepository;
  final ConnectorMetadataItemUpserter _metadataItemUpserter;
  final GoogleContactsSearchClient _contactsSearchClient;

  Future<GoogleContactRecipientResolution> resolve(
    GoogleContactRecipientResolutionRequest request,
  ) async {
    final query = normalizeGoogleContactSearchQuery(request.query);
    if (query == null) {
      throw const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.validation,
      );
    }
    final selectedEmail = normalizeGoogleContactEmailAddress(
      request.selectedEmail,
    );
    if (request.selectedEmail != null && selectedEmail == null) {
      throw const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.validation,
      );
    }
    final accounts = await _contactAccounts(request.accountId);
    if (accounts.isEmpty) {
      throw const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.notConnected,
      );
    }

    final candidates = <GoogleContactRecipientCandidate>[];
    var hasMore = false;
    var searchedAccountCount = 0;
    for (final account in accounts) {
      request.cancellationToken.throwIfCancelled();
      final remaining =
          (_boundedResolutionLimit(request.maxResults) + 1) - candidates.length;
      if (remaining <= 0) {
        hasMore = true;
        break;
      }
      final result = await _contactsSearchClient.search(
        GoogleContactsSearchRequest(
          account: _syncAccount(account),
          query: query,
          maxResults: remaining,
          cancellationToken: request.cancellationToken,
        ),
      );
      searchedAccountCount++;
      hasMore = hasMore || result.hasMore;
      for (final contact in result.contacts) {
        request.cancellationToken.throwIfCancelled();
        final row = await _metadataItemUpserter.upsert(
          account: account,
          provider: ConnectorProviderType.googleContacts,
          item: contact.toSyncItem(),
        );
        if (candidates.length >= _boundedResolutionLimit(request.maxResults)) {
          hasMore = true;
          continue;
        }
        candidates.add(
          GoogleContactRecipientCandidate(
            accountId: account.id,
            contactItemUuid: row.itemUuid,
            displayName: contact.displayName,
            emailAliases: contact.emailAddresses,
            phoneCount: contact.phoneCount,
            phoneNumbers: contact.phoneNumbers,
          ),
        );
      }
    }

    final explicit = _selectedCandidate(
      candidates,
      selectedContactItemUuid: request.selectedContactItemUuid,
      selectedEmail: selectedEmail,
    );
    final hasExplicitSelection =
        request.selectedContactItemUuid != null ||
        request.selectedEmail != null;
    if (hasExplicitSelection && explicit == null) {
      const error = ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.validation,
      );
      AppLogger.instance.event(
        LogEvents.syncConnectorMetadataJobDegraded,
        fields: {
          'provider': LogValue.name(ConnectorProviderType.googleContacts),
          'phase': LogValue.token('recipient_selection'),
        },
        error: error,
      );
      throw error;
    }
    final automatic =
        explicit ??
        (!hasExplicitSelection &&
                !hasMore &&
                candidates.length == 1 &&
                candidates.single.emailAliases.length == 1
            ? GoogleContactRecipientSelection(
                candidate: candidates.single,
                email: candidates.single.emailAliases.single,
              )
            : null);
    final selectionRequired =
        automatic == null &&
        (hasMore ||
            candidates.length > 1 ||
            candidates.any((candidate) => candidate.emailAliases.length > 1));

    return GoogleContactRecipientResolution(
      candidates: List.unmodifiable(candidates),
      hasMore: hasMore,
      searchedAccountCount: searchedAccountCount,
      selected: automatic,
      selectionRequired: selectionRequired,
    );
  }

  Future<List<ConnectorAccount>> _contactAccounts(int? accountId) async {
    if (accountId != null) {
      final account = await _metadataRepository.getAccount(
        accountId,
        includeDisconnected: false,
      );
      if (account == null) return const [];
      if (account.status != ConnectorAccountStatuses.connected) {
        return const [];
      }
      final provider = ConnectorProviderType.fromStorageValue(account.provider);
      return provider == ConnectorProviderType.googleContacts
          ? [account]
          : const [];
    }

    final accounts = await _metadataRepository.listAccounts(
      provider: ConnectorProviderType.googleContacts.storageValue,
      statuses: const [ConnectorAccountStatuses.connected],
    );
    return List.unmodifiable(
      accounts.where((account) => account.disconnectedAt == null),
    );
  }
}

class GoogleContactRecipientResolutionRequest {
  const GoogleContactRecipientResolutionRequest({
    required this.query,
    required this.maxResults,
    required this.cancellationToken,
    this.accountId,
    this.selectedContactItemUuid,
    this.selectedEmail,
  });

  final String query;
  final int maxResults;
  final ConnectorMetadataSyncCancellationToken cancellationToken;
  final int? accountId;
  final String? selectedContactItemUuid;
  final String? selectedEmail;
}

class GoogleContactRecipientResolution {
  const GoogleContactRecipientResolution({
    required this.candidates,
    required this.hasMore,
    required this.searchedAccountCount,
    this.selected,
    this.selectionRequired = false,
  });

  final List<GoogleContactRecipientCandidate> candidates;
  final bool hasMore;
  final int searchedAccountCount;
  final GoogleContactRecipientSelection? selected;
  final bool selectionRequired;

  String? get resolvedEmail => selected?.email;

  Map<String, dynamic> toCapabilityResult({String? purpose}) {
    final purposeFields = purpose == null ? null : {'purpose': purpose};
    final selectedFields = selected == null
        ? null
        : {
            'resolved_email': selected!.email,
            'selected_contact_item_uuid': selected!.candidate.contactItemUuid,
          };
    return {
      'provider': ConnectorProviderType.googleContacts.storageValue,
      ...?purposeFields,
      'results': candidates
          .map((candidate) => candidate.toJson())
          .toList(growable: false),
      'returned_count': candidates.length,
      'contact_count': candidates.length,
      'candidate_count': candidates.length,
      'email_alias_count': candidates.fold<int>(
        0,
        (total, candidate) => total + candidate.emailAliases.length,
      ),
      'phone_count': candidates.fold<int>(
        0,
        (total, candidate) => total + candidate.phoneCount,
      ),
      'resolved_count': selected == null ? 0 : 1,
      'has_more': hasMore,
      'selection_required': selectionRequired,
      'searched_account_count': searchedAccountCount,
      ...?selectedFields,
      if (selectionRequired)
        'selection_guidance':
            'Ask the user to choose one contact_item_uuid and email_alias '
            'before using this recipient in an email or calendar draft.',
    };
  }
}

class GoogleContactRecipientCandidate {
  const GoogleContactRecipientCandidate({
    required this.accountId,
    required this.contactItemUuid,
    required this.displayName,
    required this.emailAliases,
    required this.phoneCount,
    this.phoneNumbers = const [],
  });

  final int accountId;
  final String contactItemUuid;
  final String displayName;

  /// May be empty: phone-only contacts are valid search results even though
  /// they cannot be selected as email recipients.
  final List<String> emailAliases;
  final int phoneCount;
  final List<String> phoneNumbers;

  String? get primaryEmail => emailAliases.isEmpty ? null : emailAliases.first;

  Map<String, dynamic> toJson() {
    return {
      'account_id': accountId,
      'item_uuid': contactItemUuid,
      'contact_item_uuid': contactItemUuid,
      'kind': ConnectorItemKind.contact.storageValue,
      'display_name': displayName,
      'email_aliases': emailAliases,
      'email_alias_count': emailAliases.length,
      if (primaryEmail != null) 'primary_email': primaryEmail,
      'phone_count': phoneCount,
      'phone_numbers': phoneNumbers,
    };
  }
}

class GoogleContactRecipientSelection {
  const GoogleContactRecipientSelection({
    required this.candidate,
    required this.email,
  });

  final GoogleContactRecipientCandidate candidate;
  final String email;
}

GoogleContactRecipientSelection? _selectedCandidate(
  List<GoogleContactRecipientCandidate> candidates, {
  required String? selectedContactItemUuid,
  required String? selectedEmail,
}) {
  if (selectedContactItemUuid == null || selectedEmail == null) return null;
  for (final candidate in candidates) {
    if (candidate.contactItemUuid != selectedContactItemUuid) continue;
    for (final email in candidate.emailAliases) {
      if (email.toLowerCase() == selectedEmail.toLowerCase()) {
        return GoogleContactRecipientSelection(
          candidate: candidate,
          email: email,
        );
      }
    }
  }
  return null;
}

ConnectorMetadataSyncAccount _syncAccount(ConnectorAccount account) {
  return ConnectorMetadataSyncAccount(
    id: account.id,
    accountUuid: account.accountUuid,
    providerAccountIdHash: account.providerAccountIdHash,
    provider: ConnectorProviderType.googleContacts,
    grantedScopes: decodeConnectorScopes(account.grantedScopesJson),
  );
}

int _boundedResolutionLimit(int value) {
  if (value < 1) return 1;
  if (value > 30) return 30;
  return value;
}

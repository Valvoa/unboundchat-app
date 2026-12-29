// SPDX-License-Identifier: MIT
part of '../agent_capability_kernel.dart';

/// Builds a model-readable Drive breadcrumb from a resolved item path, using
/// only the cached ancestor folder names. It deliberately does NOT assert the
/// "My Drive" root: the root folder is never cached and parentless items can
/// be shared/orphaned, so a positive root claim would be unreliable. A leading
/// "…/" marks that ancestors above the shown segments were not in the local
/// cache, so the item's true depth is at least what is shown and possibly
/// deeper.
String _driveBreadcrumb(ConnectorItemPath path) {
  if (!path.resolved) {
    return '(location unknown — item not in local cache)';
  }
  if (path.segments.isEmpty) {
    // No parent folder could be named. Could be a real root item or a
    // shared/orphaned item — indistinguishable here, so make no root claim.
    return '(no parent folder in the local cache — location not confirmed)';
  }
  // The resolved ancestor names are real; only the very top may be unconfirmed
  // when the chain is incomplete.
  return path.complete
      ? path.segments.join('/')
      : '…/${path.segments.join('/')}';
}

/// Searches bounded cached Drive metadata without fetching file content.
class AgentSearchDriveMetadataCapability implements AgentCapabilityExecutor {
  const AgentSearchDriveMetadataCapability(this.connectorRepository);

  final connector_domain.ConnectorRepository connectorRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_search_drive_metadata',
    description:
        'Search or list locally cached Google Drive metadata. This reads only '
        'the connector metadata cache and returns bounded local identifiers, '
        'safe display names, MIME types, modified times, account aliases, and '
        'cached snippets when available. It never fetches full Drive content '
        'or returns raw provider IDs. '
        'To see what is INSIDE a folder, first find the folder (search by '
        'name with kind="folder"), then call again passing that folder\'s '
        'item_uuid as parent_item_uuid to list its direct children. Each '
        'result includes its own item_uuid and kind, so you can open a '
        'sub-folder by passing its item_uuid as the next parent_item_uuid. '
        'Each result also includes its resolved location: "path" is the '
        'folder breadcrumb built from cached parent folder names and '
        '"parent_display_name" is the immediate parent folder. The app cannot '
        'confirm the "My Drive" root, so never claim an item sits in the drive '
        'root. When "path_complete" is false, higher-level folders above the '
        'shown ones are not cached — do NOT invent them; if the exact location '
        'matters, open parent folders to confirm. Report the location using '
        'these fields rather than guessing. '
        'For files, "importable"/"fetchable" tell you up front whether the '
        'item can be read or imported; when they are false (e.g. '
        'unsupported_reason="legacy_office" for old .doc/.xls/.ppt files), do '
        'NOT attempt to import or fetch it — tell the user it is unsupported '
        'and suggest converting it to a modern format (Google Doc, .docx, or '
        '.pdf). '
        'Do not repeat the same search when a result already answers the '
        'user; summarize what you found instead.',
    requiredPermissionCategory: AgentPermissionCategory.connectorMetadataRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'query': {'type': 'string', 'maxLength': 128},
        'account_id': {'type': 'integer', 'minimum': 1},
        'kind': {
          'type': 'string',
          'enum': ['file', 'folder', 'any'],
        },
        'parent_item_uuid': {
          'type': 'string',
          'maxLength': 64,
          'description':
              'List only the direct children of the folder with this '
              'item_uuid (from an earlier result). Use this to open a folder '
              'and see its contents.',
        },
        'mime_types': {
          'type': 'array',
          'items': {'type': 'string', 'maxLength': 127},
          'maxItems': 20,
        },
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 50},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final accountId = optionalPositiveIntArgument(call.arguments['account_id']);
    if (call.arguments.containsKey('account_id') && accountId == null) {
      return AgentCapabilityResult.failure('Invalid Drive account_id.');
    }

    final kind = driveMetadataKindArgument(call.arguments['kind']);
    if (kind == ConnectorItemKind.unknown) {
      return AgentCapabilityResult.failure('Invalid Drive metadata kind.');
    }

    final mimeTypes = safeConnectorMimeTypes(call.arguments['mime_types']);
    if (mimeTypes == null) {
      return AgentCapabilityResult.failure('Invalid Drive MIME type filter.');
    }

    final limit = boundedPositiveIntArgument(
      call.arguments['limit'],
      fallback: 20,
      min: 1,
      max: 50,
    );
    // A missing account would otherwise read as an empty cache; surface it
    // as a structured auth failure so the run UI can offer Connect Google.
    final connectedAccounts = await connectorRepository.listAccounts(
      provider: ConnectorProviderType.googleDrive,
      statuses: const {ConnectorAccountStatus.connected},
    );
    if (connectedAccounts.isEmpty) {
      return connectorNotConnectedFailure(
        family: AgentConnectorFamily.drive,
        message: 'No connected Google Drive account found.',
      );
    }

    final parentItemUuid = safeConnectorItemUuid(
      call.arguments['parent_item_uuid'],
    );
    if (call.arguments.containsKey('parent_item_uuid') &&
        parentItemUuid == null) {
      return AgentCapabilityResult.failure('Invalid Drive parent_item_uuid.');
    }
    // When browsing into a folder, confirm the folder exists first so an
    // empty result reads as "empty/uncached folder" rather than nudging the
    // model to keep re-searching for a container that is not there.
    ConnectorItemSummary? parentFolder;
    if (parentItemUuid != null) {
      parentFolder = await connectorRepository.getItemByUuid(
        itemUuid: parentItemUuid,
        accountId: accountId,
        provider: ConnectorProviderType.googleDrive,
      );
      if (parentFolder == null) {
        return AgentCapabilityResult.ok({
          'results': const <Map<String, dynamic>>[],
          'returned_count': 0,
          'has_more': false,
          'parent_item_uuid': parentItemUuid,
          'note':
              'No cached Drive item matches that parent_item_uuid. It may be '
              'stale or from a different account. Do not retry the same call; '
              'search for the folder by name to get a current item_uuid.',
        });
      }
    }

    final query = safeConnectorSearchText(call.arguments['query']);
    final requestedLimit = limit + 1;
    final items = query == null
        ? await connectorRepository.listItems(
            accountId: accountId,
            provider: ConnectorProviderType.googleDrive,
            kind: kind,
            mimeTypes: mimeTypes.isEmpty ? null : mimeTypes,
            parentItemUuid: parentItemUuid,
            includeDeleted: false,
            limit: requestedLimit,
          )
        : await connectorRepository.searchItems(
            query: query,
            accountId: accountId,
            provider: ConnectorProviderType.googleDrive,
            kind: kind,
            mimeTypes: mimeTypes.isEmpty ? null : mimeTypes,
            parentItemUuid: parentItemUuid,
            includeDeleted: false,
            limit: requestedLimit,
          );
    call.throwIfCancelled();

    final visible = items.take(limit).toList(growable: false);
    final accountsById = <int, ConnectorAccountSummary?>{};
    final results = <Map<String, dynamic>>[];
    for (final item in visible) {
      call.throwIfCancelled();
      final account = await connectorAccount(
        connectorRepository,
        accountsById,
        item.accountId,
      );
      // Resolve the folder location so the model never has to guess where a
      // found item lives (the "reported root when it was nested" bug). The
      // resolver walks cached parent pointers to the root and returns only
      // safe display names; when an ancestor is not cached, path_complete is
      // false so the model must browse up instead of assuming the drive root.
      final path = await connectorRepository.resolveItemPath(
        itemUuid: item.itemUuid,
        accountId: item.accountId,
        provider: ConnectorProviderType.googleDrive,
      );
      // Importability hint so the model does not waste tool calls trying to
      // import/fetch a type the fetch layer will reject (e.g. legacy .doc).
      // Folders have no content to fetch, so the flags are omitted for them.
      final mimeSupport = item.kind == ConnectorItemKind.folder
          ? null
          : classifyConnectorMimeSupport(
              provider: ConnectorProviderType.googleDrive,
              kind: item.kind,
              mimeType: item.mimeType,
            );
      results.add({
        'account_id': item.accountId,
        'item_uuid': item.itemUuid,
        'display_name': item.title,
        'kind': item.kind.storageValue,
        'mime_type': item.mimeType,
        'modified_time': item.providerUpdatedAt?.toUtc().toIso8601String(),
        'account_alias': connectorAccountAlias(account),
        'parent_display_name': ?path.parentDisplayName,
        'path': _driveBreadcrumb(path),
        'path_complete': path.complete,
        if (mimeSupport != null) ...{
          'importable': mimeSupport.importable,
          'fetchable': mimeSupport.fetchable,
          if (mimeSupport.exportViaGoogle) 'exportable_via_google': true,
          if (mimeSupport.unsupportedReason != null)
            'unsupported_reason': mimeSupport.unsupportedReason,
        },
        if (item.snippet != null) ...{
          'snippet': item.snippet!.text,
          'snippet_source': item.snippetSource,
          'snippet_refreshed_at': item.snippetRefreshedAt
              ?.toUtc()
              .toIso8601String(),
          'snippet_stale': item.snippetStale,
        },
      });
    }

    final hasMore = items.length > limit;
    // Only ambiguous when the model still has to disambiguate for a follow-up
    // action. A folder listing (parent_item_uuid set) is a browse result, not
    // a target-selection, so it must not carry the "identify one item" nudge.
    final ambiguous = parentItemUuid == null && (hasMore || results.length > 1);
    final rawParentTitle = parentFolder?.title;
    final parentDisplayName =
        (rawParentTitle != null && rawParentTitle.isNotEmpty)
        ? rawParentTitle
        : null;
    return AgentCapabilityResult.ok({
      'results': results,
      'returned_count': results.length,
      'has_more': hasMore,
      'parent_item_uuid': ?parentItemUuid,
      'parent_display_name': ?parentDisplayName,
      if (parentItemUuid != null && results.isEmpty)
        'note':
            'This folder has no cached child items. It may be empty, or its '
            'contents may not be in the local metadata cache yet. Tell the '
            'user what you found; do not retry the same call.',
      if (ambiguous)
        'ambiguity_guidance':
            'Multiple Drive metadata results matched. If the user asked to '
            'browse or list, summarize these results and answer now. If a '
            'follow-up action needs one specific item, use account_id and '
            'item_uuid to identify it first.',
    });
  }
}

/// Lists bounded cached Gmail inbox metadata without fetching message bodies.
class AgentListGmailInboxCapability implements AgentCapabilityExecutor {
  const AgentListGmailInboxCapability(
    this.connectorRepository,
    this.metadataRepository,
  );

  final connector_domain.ConnectorRepository connectorRepository;
  final ConnectorMetadataRepository metadataRepository;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_list_gmail_inbox',
    description:
        'List locally cached Gmail inbox message or thread metadata. This '
        'returns local connector identifiers, bounded cached subjects, sender '
        'summaries, timestamps, labels, and snippets when present. It never '
        'fetches Gmail bodies, raw messages, attachments, or raw provider IDs.',
    requiredPermissionCategory: AgentPermissionCategory.connectorMetadataRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'mode': {
          'type': 'string',
          'enum': ['messages', 'threads'],
        },
        'account_id': {'type': 'integer', 'minimum': 1},
        'label_ids': {
          'type': 'array',
          'items': {'type': 'string', 'maxLength': 64},
          'maxItems': 20,
        },
        'limit': {'type': 'integer', 'minimum': 1, 'maximum': 50},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final accountId = optionalPositiveIntArgument(call.arguments['account_id']);
    if (call.arguments.containsKey('account_id') && accountId == null) {
      return AgentCapabilityResult.failure('Invalid Gmail account_id.');
    }

    final kind = gmailInboxKindArgument(call.arguments['mode']);
    if (kind == ConnectorItemKind.unknown) {
      return AgentCapabilityResult.failure('Invalid Gmail inbox mode.');
    }

    final labelIds = safeGmailLabelIds(call.arguments['label_ids']);
    if (labelIds == null) {
      return AgentCapabilityResult.failure('Invalid Gmail label filter.');
    }

    final limit = boundedPositiveIntArgument(
      call.arguments['limit'],
      fallback: 20,
      min: 1,
      max: 50,
    );
    // A missing account would otherwise read as an empty inbox; surface it
    // as a structured auth failure so the run UI can offer Connect Google.
    final connectedAccounts = await connectorRepository.listAccounts(
      provider: ConnectorProviderType.gmail,
      statuses: const {ConnectorAccountStatus.connected},
    );
    if (connectedAccounts.isEmpty) {
      return connectorNotConnectedFailure(
        family: AgentConnectorFamily.gmail,
        message: 'No connected Gmail account found.',
      );
    }

    final requestedLimit = limit + 1;
    final items = await connectorRepository.listGmailInboxMetadata(
      accountId: accountId,
      kind: kind,
      labelIds: labelIds.isEmpty ? null : labelIds,
      includeDeleted: false,
      limit: requestedLimit,
    );
    call.throwIfCancelled();

    final visible = items.take(limit).toList(growable: false);
    final results = <Map<String, dynamic>>[];
    for (final item in visible) {
      call.throwIfCancelled();
      results.add({
        'account_id': item.accountId,
        'item_uuid': item.itemUuid,
        if (item.kind == ConnectorItemKind.message)
          'message_item_uuid': item.itemUuid,
        if (item.threadItemUuid != null)
          'thread_item_uuid': item.threadItemUuid,
        'kind': item.kind.storageValue,
        'subject': item.subject,
        'sender_summary': item.senderDisplaySummary,
        'timestamp': item.providerUpdatedAt?.toUtc().toIso8601String(),
        'labels': item.labelIds,
        'label_count': item.labelCount,
        if (item.messageCount != null) 'message_count': item.messageCount,
        if (item.snippet != null) ...{
          'snippet': item.snippet!.text,
          'snippet_source': item.snippetSource,
          'snippet_refreshed_at': item.snippetRefreshedAt
              ?.toUtc()
              .toIso8601String(),
          'snippet_stale': item.snippetStale,
        },
      });
    }

    // An empty cache is indistinguishable from an empty inbox unless the
    // sync state says otherwise; surface it so the model does not claim
    // "your inbox is empty" while Gmail metadata sync is failing.
    Map<String, dynamic> syncFields = const {};
    if (results.isEmpty) {
      syncFields = await _gmailInboxSyncStateFields(
        accounts: accountId == null
            ? connectedAccounts
            : connectedAccounts
                  .where((account) => account.id == accountId)
                  .toList(growable: false),
        kind: kind,
      );
    }

    return AgentCapabilityResult.ok({
      'provider': ConnectorProviderType.gmail.storageValue,
      'mode': kind == ConnectorItemKind.thread ? 'threads' : 'messages',
      'results': results,
      'returned_count': results.length,
      'has_more': items.length > limit,
      ...syncFields,
    });
  }

  Future<Map<String, dynamic>> _gmailInboxSyncStateFields({
    required List<ConnectorAccountSummary> accounts,
    required ConnectorItemKind kind,
  }) async {
    var neverSynced = false;
    String? failedErrorType;
    for (final account in accounts) {
      final cursor = await metadataRepository.getCursor(
        accountId: account.id,
        itemType: kind.storageValue,
        cursorKind: connectorMetadataCursorKind,
      );
      if (cursor == null || cursor.lastCompletedAt == null) {
        neverSynced = true;
      }
      if (cursor?.status == ConnectorCursorStatuses.error) {
        failedErrorType ??= cursor?.errorType;
      }
    }
    if (failedErrorType != null) {
      return {
        'sync_status': 'failed',
        'sync_error_type': failedErrorType,
        'sync_hint':
            'Gmail metadata sync is failing, so this empty result reflects '
            'a failing local cache — not necessarily an empty inbox. Report '
            'the sync problem instead of concluding there is no mail.',
      };
    }
    if (neverSynced) {
      return {
        'sync_status': 'never_synced',
        'sync_hint':
            'Gmail metadata has not completed a sync yet, so this empty '
            'result may only mean the local cache is not populated — not '
            'necessarily an empty inbox.',
      };
    }
    return const {'sync_status': 'ok'};
  }
}

/// Searches Gmail threads and returns bounded local connector handles and metadata.
class AgentSearchGmailCapability implements AgentCapabilityExecutor {
  const AgentSearchGmailCapability({
    required this.metadataRepository,
    required this.metadataItemUpserter,
    required this.gmailSearchClient,
  });

  final ConnectorMetadataRepository metadataRepository;
  final ConnectorMetadataItemUpserter metadataItemUpserter;
  final GoogleGmailSearchClient gmailSearchClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_search_gmail',
    egress: [
      AgentEgressField(argument: 'query', kind: AgentEgressKind.searchQuery),
      AgentEgressField(
        argument: 'start_date',
        kind: AgentEgressKind.searchQuery,
      ),
      AgentEgressField(argument: 'end_date', kind: AgentEgressKind.searchQuery),
      AgentEgressField(
        argument: 'label_ids',
        kind: AgentEgressKind.searchQuery,
      ),
      AgentEgressField(
        argument: 'max_results',
        kind: AgentEgressKind.searchQuery,
      ),
    ],
    description:
        'Search Gmail threads with provider query syntax and optional date or '
        'label filters, then return local connector thread identifiers, '
        'bounded subjects, sender summaries, timestamps, labels, and snippets. '
        'This uses Gmail readonly access for search but fetches metadata only; '
        'it never fetches message bodies, attachments, raw messages, drafts, '
        'sends, modifies, or returns raw provider IDs.',
    requiredPermissionCategory: AgentPermissionCategory.connectorMetadataRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['query'],
      'properties': {
        'query': {'type': 'string', 'maxLength': 256},
        'start_date': {'type': 'string', 'pattern': r'^\d{4}-\d{2}-\d{2}$'},
        'end_date': {'type': 'string', 'pattern': r'^\d{4}-\d{2}-\d{2}$'},
        'label_ids': {
          'type': 'array',
          'items': {'type': 'string', 'maxLength': 64},
          'maxItems': 20,
        },
        'account_id': {'type': 'integer', 'minimum': 1},
        'max_results': {'type': 'integer', 'minimum': 1, 'maximum': 50},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final query = normalizeGmailSearchQuery(call.arguments['query']);
    if (query == null) {
      return AgentCapabilityResult.failure('Invalid Gmail search query.');
    }

    final accountId = optionalPositiveIntArgument(call.arguments['account_id']);
    if (call.arguments.containsKey('account_id') && accountId == null) {
      return AgentCapabilityResult.failure('Invalid Gmail account_id.');
    }

    final startDate = gmailSearchDateArgument(call.arguments['start_date']);
    if (call.arguments['start_date'] != null && startDate == null) {
      return AgentCapabilityResult.failure('Invalid Gmail search start_date.');
    }
    final endDate = gmailSearchDateArgument(call.arguments['end_date']);
    if (call.arguments['end_date'] != null && endDate == null) {
      return AgentCapabilityResult.failure('Invalid Gmail search end_date.');
    }
    if (startDate != null && endDate != null && startDate.isAfter(endDate)) {
      return AgentCapabilityResult.failure('Invalid Gmail search date range.');
    }

    final labelIds = safeGmailLabelIds(call.arguments['label_ids']);
    if (labelIds == null) {
      return AgentCapabilityResult.failure('Invalid Gmail label filter.');
    }

    final maxResults = boundedPositiveIntArgument(
      call.arguments['max_results'],
      fallback: 10,
      min: 1,
      max: 50,
    );
    final accounts = await gmailSearchAccounts(
      metadataRepository,
      accountId: accountId,
    );
    if (accounts.isEmpty) {
      return connectorNotConnectedFailure(
        family: AgentConnectorFamily.gmail,
        message: 'No connected Gmail account found.',
      );
    }

    final results = <Map<String, dynamic>>[];
    var hasMore = false;
    var searchedAccountCount = 0;
    try {
      for (final account in accounts) {
        call.throwIfCancelled();
        final remaining = (maxResults + 1) - results.length;
        if (remaining <= 0) {
          hasMore = true;
          break;
        }
        final searchResult = await gmailSearchClient.search(
          GoogleGmailSearchRequest(
            account: gmailSearchAccount(account),
            query: query,
            startDate: startDate,
            endDate: endDate,
            labelIds: labelIds,
            maxResults: remaining,
            cancellationToken: ConnectorMetadataSyncCancellationToken(
              call.isCancelled,
            ),
          ),
        );
        searchedAccountCount++;
        hasMore = hasMore || searchResult.hasMore;
        for (final item in searchResult.items) {
          call.throwIfCancelled();
          if (item.kind != ConnectorItemKind.thread) continue;
          final row = await metadataItemUpserter.upsert(
            account: account,
            provider: ConnectorProviderType.gmail,
            item: item,
          );
          if (results.length >= maxResults) {
            hasMore = true;
            continue;
          }
          results.add(gmailSearchResultData(row));
        }
      }
    } on ConnectorMetadataSyncCancelled {
      throw const AgentCapabilityCancelledException();
    } on ConnectorMetadataSyncException catch (error) {
      final errorType = error.type.storageValue;
      return AgentCapabilityResult(
        data: withConnectorAuthFamilyFields(
          {
            'status': 'failed',
            'error_type': errorType,
            ...connectorProviderDetailFields(error),
            'error': 'Gmail search failed.',
          },
          family: AgentConnectorFamily.gmail,
          scopeClass: AgentConnectorScopeClass.read,
        ),
        error:
            'Gmail search failed: $errorType.'
            '${connectorSyncFailureHint(error.type)}',
      );
    }

    final selectionRequired = hasMore || results.length > 1;
    return AgentCapabilityResult.ok({
      'provider': ConnectorProviderType.gmail.storageValue,
      'results': results,
      'returned_count': results.length,
      'has_more': hasMore,
      'selection_required': selectionRequired,
      'searched_account_count': searchedAccountCount,
      if (selectionRequired)
        'selection_guidance':
            'Multiple Gmail threads may match. Ask the user to choose one '
            'local thread_item_uuid before any later draft, reply, or send '
            'workflow.',
    });
  }
}

/// Resolves contact recipient choices without sending or mutating provider data.
class AgentResolveContactRecipientsCapability
    implements AgentCapabilityExecutor {
  const AgentResolveContactRecipientsCapability(this.recipientResolver);

  final GoogleContactRecipientResolver recipientResolver;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_resolve_recipients',
    egress: [
      AgentEgressField(argument: 'query', kind: AgentEgressKind.searchQuery),
      AgentEgressField(
        argument: 'max_results',
        kind: AgentEgressKind.searchQuery,
      ),
    ],
    description:
        'Search Google Contacts by name, nickname, email, or phone number. '
        'Returns local contact_item_uuid handles, bounded contact display '
        'names, email aliases, and phone numbers. Contacts without an email '
        'address are still returned (with their phone numbers) but cannot be '
        'selected as email or calendar recipients. This reads Contacts data '
        'for lookup and recipient selection; it never sends email, creates '
        'drafts, sends calendar invitations, writes contacts, or authorizes '
        'later writes.',
    requiredPermissionCategory: AgentPermissionCategory.connectorMetadataRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['query'],
      'properties': {
        'query': {'type': 'string', 'maxLength': 128},
        'purpose': {
          'type': 'string',
          'enum': ['email_to', 'email_cc', 'email_bcc', 'calendar_attendees'],
        },
        'account_id': {'type': 'integer', 'minimum': 1},
        'max_results': {'type': 'integer', 'minimum': 1, 'maximum': 30},
        'selected_contact_item_uuid': {'type': 'string', 'maxLength': 64},
        'selected_email': {'type': 'string', 'maxLength': 254},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final query = normalizeGoogleContactSearchQuery(call.arguments['query']);
    if (query == null) {
      return AgentCapabilityResult.failure('Invalid Contacts search query.');
    }

    final purpose = contactRecipientPurpose(call.arguments['purpose']);
    if (call.arguments.containsKey('purpose') && purpose == null) {
      return AgentCapabilityResult.failure(
        'Invalid Contacts recipient purpose.',
      );
    }

    final accountId = optionalPositiveIntArgument(call.arguments['account_id']);
    if (call.arguments.containsKey('account_id') && accountId == null) {
      return AgentCapabilityResult.failure('Invalid Contacts account_id.');
    }

    final selectedContactItemUuid = safeConnectorItemUuid(
      call.arguments['selected_contact_item_uuid'],
    );
    if (call.arguments['selected_contact_item_uuid'] != null &&
        selectedContactItemUuid == null) {
      return AgentCapabilityResult.failure(
        'Invalid Contacts selected_contact_item_uuid.',
      );
    }
    final selectedEmail = normalizeGoogleContactEmailAddress(
      call.arguments['selected_email'],
    );
    if (call.arguments['selected_email'] != null && selectedEmail == null) {
      return AgentCapabilityResult.failure('Invalid Contacts selected_email.');
    }

    final maxResults = boundedPositiveIntArgument(
      call.arguments['max_results'],
      fallback: 10,
      min: 1,
      max: 30,
    );
    try {
      final resolution = await recipientResolver.resolve(
        GoogleContactRecipientResolutionRequest(
          query: query,
          accountId: accountId,
          maxResults: maxResults,
          selectedContactItemUuid: selectedContactItemUuid,
          selectedEmail: selectedEmail,
          cancellationToken: ConnectorMetadataSyncCancellationToken(
            call.isCancelled,
          ),
        ),
      );
      return AgentCapabilityResult.ok(
        resolution.toCapabilityResult(purpose: purpose),
      );
    } on ConnectorMetadataSyncCancelled {
      throw const AgentCapabilityCancelledException();
    } on ConnectorMetadataSyncException catch (error) {
      final errorType = error.type.storageValue;
      final message = error.type == ConnectorMetadataSyncErrorType.notConnected
          ? 'No connected Google Contacts account found'
          : 'Contacts recipient resolution failed';
      return AgentCapabilityResult(
        data: withConnectorAuthFamilyFields(
          {
            'status': 'failed',
            'error_type': errorType,
            ...connectorProviderDetailFields(error),
            'error': '$message.',
          },
          family: AgentConnectorFamily.contacts,
          scopeClass: AgentConnectorScopeClass.read,
        ),
        error:
            '$message: $errorType.'
            '${connectorSyncFailureHint(error.type)}',
      );
    }
  }
}

/// Lists a bounded calendar agenda and caches metadata under local identifiers.
class AgentListCalendarEventsCapability implements AgentCapabilityExecutor {
  const AgentListCalendarEventsCapability({
    required this.metadataRepository,
    required this.metadataItemUpserter,
    required this.calendarReadClient,
  });

  final ConnectorMetadataRepository metadataRepository;
  final ConnectorMetadataItemUpserter metadataItemUpserter;
  final GoogleCalendarReadClient calendarReadClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_list_calendar_events',
    egress: [
      AgentEgressField(
        argument: 'start_time',
        kind: AgentEgressKind.searchQuery,
      ),
      AgentEgressField(argument: 'end_time', kind: AgentEgressKind.searchQuery),
      AgentEgressField(
        argument: 'max_results',
        kind: AgentEgressKind.searchQuery,
      ),
      AgentEgressField(
        argument: 'calendar_id_alias',
        kind: AgentEgressKind.url,
      ),
    ],
    description:
        'List Google Calendar agenda events for a bounded date range, cache '
        'metadata only, and return local connector event identifiers plus '
        'calendar aliases, times, bounded titles/snippets when visible, '
        'location summaries, attendee counts, and update timestamps. This '
        'never returns raw provider calendar or event IDs, descriptions, '
        'attendee identities, OAuth data, or performs external writes.',
    requiredPermissionCategory: AgentPermissionCategory.connectorMetadataRead,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['start_time', 'end_time'],
      'properties': {
        'start_time': {
          'type': 'string',
          'description': 'ISO-8601 date-time or YYYY-MM-DD inclusive start.',
        },
        'end_time': {
          'type': 'string',
          'description': 'ISO-8601 date-time or YYYY-MM-DD exclusive end.',
        },
        'account_id': {'type': 'integer', 'minimum': 1},
        'calendar_id_alias': {
          'type': 'string',
          'pattern': r'^cal_[a-f0-9]{16}$',
        },
        'max_results': {'type': 'integer', 'minimum': 1, 'maximum': 50},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final startTime = calendarReadDateTimeArgument(
      call.arguments['start_time'],
    );
    if (startTime == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar event start_time.',
      );
    }
    final endTime = calendarReadDateTimeArgument(call.arguments['end_time']);
    if (endTime == null) {
      return AgentCapabilityResult.failure('Invalid Calendar event end_time.');
    }
    if (!endTime.isAfter(startTime)) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar event date range.',
      );
    }
    if (endTime.difference(startTime) > const Duration(days: 31)) {
      return AgentCapabilityResult.failure(
        'Calendar event date range is too large.',
      );
    }

    final accountId = optionalPositiveIntArgument(call.arguments['account_id']);
    if (call.arguments.containsKey('account_id') && accountId == null) {
      return AgentCapabilityResult.failure('Invalid Calendar account_id.');
    }

    final calendarIdAlias = normalizeGoogleCalendarAlias(
      call.arguments['calendar_id_alias'],
    );
    if (call.arguments['calendar_id_alias'] != null &&
        calendarIdAlias == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar calendar_id_alias.',
      );
    }

    final maxResults = boundedPositiveIntArgument(
      call.arguments['max_results'],
      fallback: 10,
      min: 1,
      max: 50,
    );
    final selection = await calendarReadAccounts(
      metadataRepository,
      accountId: accountId,
    );
    final accounts = selection.accounts;
    if (accounts.isEmpty) {
      return calendarNotConnectedFailure(
        accountSelected: accountId != null,
        accountRef: selection.accountRef,
      );
    }

    final calendarsByAlias = <String, Map<String, dynamic>>{};
    final results = <Map<String, dynamic>>[];
    var hasMore = false;
    var searchedAccountCount = 0;
    String? affectedAccountRef;
    try {
      for (final account in accounts) {
        call.throwIfCancelled();
        affectedAccountRef = account.accountUuid;
        final remaining = (maxResults + 1) - results.length;
        if (remaining <= 0) {
          hasMore = true;
          break;
        }
        final readResult = await calendarReadClient.listEvents(
          GoogleCalendarReadRequest(
            account: calendarReadAccount(account),
            startTime: startTime,
            endTime: endTime,
            maxResults: remaining,
            cancellationToken: ConnectorMetadataSyncCancellationToken(
              call.isCancelled,
            ),
            calendarIdAlias: calendarIdAlias,
          ),
        );
        searchedAccountCount++;
        hasMore = hasMore || readResult.hasMore;
        for (final calendar in readResult.calendars) {
          calendarsByAlias['${account.id}:${calendar.calendarIdAlias}'] = {
            'account_id': account.id,
            'calendar_id_alias': calendar.calendarIdAlias,
            'primary': calendar.primary,
            if (calendar.timeZone != null) 'time_zone': calendar.timeZone,
          };
        }
        for (final event in readResult.events) {
          call.throwIfCancelled();
          final row = await metadataItemUpserter.upsert(
            account: account,
            provider: ConnectorProviderType.googleCalendar,
            item: event.toSyncItem(),
          );
          if (results.length >= maxResults) {
            hasMore = true;
            continue;
          }
          results.add(calendarReadResultData(row));
        }
      }
    } on ConnectorMetadataSyncCancelled {
      throw const AgentCapabilityCancelledException();
    } on ConnectorMetadataSyncException catch (error) {
      final errorType = error.type.storageValue;
      return AgentCapabilityResult(
        data: calendarAuthFailureFields(
          {
            'status': 'failed',
            'error_type': errorType,
            ...connectorProviderDetailFields(error),
            'error': 'Calendar event listing failed.',
          },
          accountRef: affectedAccountRef,
          scopeClass: AgentConnectorScopeClass.read,
        ),
        error:
            'Calendar event listing failed: $errorType.'
            '${connectorSyncFailureHint(error.type)}',
      );
    }

    return AgentCapabilityResult.ok({
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'results': results,
      'calendars': calendarsByAlias.values.toList(growable: false),
      'returned_count': results.length,
      'event_count': results.length,
      'calendar_count': calendarsByAlias.length,
      'has_more': hasMore,
      'searched_account_count': searchedAccountCount,
    });
  }
}

/// Derives bounded meeting slots from calendar busy intervals without writing events.
class AgentFindCalendarAvailabilityCapability
    implements AgentCapabilityExecutor {
  const AgentFindCalendarAvailabilityCapability({
    required this.metadataRepository,
    required this.calendarReadClient,
  });

  final ConnectorMetadataRepository metadataRepository;
  final GoogleCalendarReadClient calendarReadClient;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'agent_connector_find_calendar_availability',
    egress: [
      AgentEgressField(
        argument: 'start_time',
        kind: AgentEgressKind.searchQuery,
      ),
      AgentEgressField(argument: 'end_time', kind: AgentEgressKind.searchQuery),
      AgentEgressField(
        argument: 'calendar_id_aliases',
        kind: AgentEgressKind.url,
      ),
      AgentEgressField(
        argument: 'attendee_calendar_aliases',
        kind: AgentEgressKind.url,
      ),
    ],
    description:
        'Find available meeting slots from Google Calendar busy intervals for '
        'a bounded date range and duration. Returns candidate slots and '
        'conflict summaries only; it never returns event titles, locations, '
        'descriptions, attendee identities, raw provider IDs, OAuth data, or '
        'performs external writes.',
    requiredPermissionCategory: AgentPermissionCategory.connectorMetadataRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.expensive,
    parameters: {
      'type': 'object',
      'required': ['start_time', 'end_time', 'duration_minutes'],
      'properties': {
        'start_time': {
          'type': 'string',
          'description': 'ISO-8601 date-time or YYYY-MM-DD inclusive start.',
        },
        'end_time': {
          'type': 'string',
          'description': 'ISO-8601 date-time or YYYY-MM-DD exclusive end.',
        },
        'duration_minutes': {'type': 'integer', 'minimum': 1, 'maximum': 480},
        'timezone': {'type': 'string', 'maxLength': 80},
        'prefer_working_hours': {'type': 'boolean'},
        'working_hours_start': {'type': 'string', 'pattern': r'^\d{2}:\d{2}$'},
        'working_hours_end': {'type': 'string', 'pattern': r'^\d{2}:\d{2}$'},
        'working_days': {
          'type': 'array',
          'items': {'type': 'integer', 'minimum': 1, 'maximum': 7},
          'maxItems': 7,
        },
        'calendar_id_aliases': {
          'type': 'array',
          'items': {'type': 'string', 'pattern': r'^cal_[a-f0-9]{16}$'},
          'maxItems': 20,
        },
        'attendee_calendar_aliases': {
          'type': 'array',
          'items': {'type': 'string', 'pattern': r'^cal_[a-f0-9]{16}$'},
          'maxItems': 20,
        },
        'account_id': {'type': 'integer', 'minimum': 1},
        'max_candidates': {'type': 'integer', 'minimum': 1, 'maximum': 20},
        'max_conflicts': {'type': 'integer', 'minimum': 0, 'maximum': 50},
        'step_minutes': {'type': 'integer', 'minimum': 5, 'maximum': 240},
      },
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    call.throwIfCancelled();
    final startTime = calendarReadDateTimeArgument(
      call.arguments['start_time'],
    );
    if (startTime == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability start_time.',
      );
    }
    final endTime = calendarReadDateTimeArgument(call.arguments['end_time']);
    if (endTime == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability end_time.',
      );
    }
    if (!endTime.isAfter(startTime)) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability date range.',
      );
    }
    if (endTime.difference(startTime) > const Duration(days: 31)) {
      return AgentCapabilityResult.failure(
        'Calendar availability date range is too large.',
      );
    }

    final durationMinutes = positiveIntArgument(
      call.arguments['duration_minutes'],
    );
    if (durationMinutes == null || durationMinutes > 480) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability duration_minutes.',
      );
    }
    final duration = Duration(minutes: durationMinutes);
    if (duration > endTime.difference(startTime)) {
      return AgentCapabilityResult.failure(
        'Calendar availability duration exceeds date range.',
      );
    }

    final timezone = calendarAvailabilityTimeZoneArgument(
      call.arguments['timezone'],
    );
    if (call.arguments['timezone'] != null && timezone == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability timezone.',
      );
    }

    final accountId = optionalPositiveIntArgument(call.arguments['account_id']);
    if (call.arguments.containsKey('account_id') && accountId == null) {
      return AgentCapabilityResult.failure('Invalid Calendar account_id.');
    }

    final calendarAliases = calendarAvailabilityAliases([
      call.arguments['calendar_id_aliases'],
      call.arguments['attendee_calendar_aliases'],
    ]);
    if (calendarAliases == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability calendar aliases.',
      );
    }

    final preferWorkingHours = call.arguments['prefer_working_hours'] is bool
        ? call.arguments['prefer_working_hours'] as bool
        : true;
    final fixedOffsetMinutes = calendarAvailabilityFixedOffsetMinutes(
      timezoneRaw: call.arguments['timezone'],
      startTimeRaw: call.arguments['start_time'],
    );
    final workingHours = preferWorkingHours
        ? calendarAvailabilityWorkingHours(
            startRaw: call.arguments['working_hours_start'],
            endRaw: call.arguments['working_hours_end'],
            weekdaysRaw: call.arguments['working_days'],
            offsetMinutes:
                fixedOffsetMinutes ?? deviceUtcOffsetMinutes(DateTime.now()),
            // Without an explicit fixed offset, track the device timezone
            // per day so windows stay correct across DST transitions.
            utcOffsetResolver: fixedOffsetMinutes == null
                ? deviceUtcOffsetMinutes
                : null,
          )
        : null;
    if (preferWorkingHours && workingHours == null) {
      return AgentCapabilityResult.failure(
        'Invalid Calendar availability working hours.',
      );
    }

    final maxCandidates = boundedPositiveIntArgument(
      call.arguments['max_candidates'],
      fallback: 5,
      min: 1,
      max: 20,
    );
    final maxConflicts = boundedNonNegativeIntArgument(
      call.arguments['max_conflicts'],
      fallback: 10,
      min: 0,
      max: 50,
    );
    final stepMinutes = boundedPositiveIntArgument(
      call.arguments['step_minutes'],
      fallback: 30,
      min: 5,
      max: 240,
    );

    final selection = await calendarReadAccounts(
      metadataRepository,
      accountId: accountId,
    );
    final accounts = selection.accounts;
    if (accounts.isEmpty) {
      return calendarNotConnectedFailure(
        accountSelected: accountId != null,
        accountRef: selection.accountRef,
      );
    }

    final busyBlocks = <AgentCalendarBusyBlock>[];
    final calendarAliasesSeen = <String>{};
    var hasMore = false;
    var searchedAccountCount = 0;
    String? affectedAccountRef;
    try {
      for (final account in accounts) {
        call.throwIfCancelled();
        affectedAccountRef = account.accountUuid;
        final busyResult = await calendarReadClient.listBusy(
          GoogleCalendarBusyRequest(
            account: calendarReadAccount(account),
            startTime: startTime,
            endTime: endTime,
            maxBusyIntervals: 200,
            cancellationToken: ConnectorMetadataSyncCancellationToken(
              call.isCancelled,
            ),
            calendarIdAliases: calendarAliases,
          ),
        );
        searchedAccountCount++;
        hasMore = hasMore || busyResult.hasMore;
        for (final calendar in busyResult.calendars) {
          calendarAliasesSeen.add(calendar.calendarIdAlias);
        }
        for (final interval in busyResult.intervals) {
          busyBlocks.add(
            AgentCalendarBusyBlock(
              calendarIdAlias: interval.calendarIdAlias,
              startTime: interval.startTime,
              endTime: interval.endTime,
              isAllDay: interval.isAllDay,
            ),
          );
        }
      }
    } on ConnectorMetadataSyncCancelled {
      throw const AgentCapabilityCancelledException();
    } on ConnectorMetadataSyncException catch (error) {
      final errorType = error.type.storageValue;
      return AgentCapabilityResult(
        data: calendarAuthFailureFields(
          {
            'status': 'failed',
            'error_type': errorType,
            ...connectorProviderDetailFields(error),
            'error': 'Calendar availability lookup failed.',
          },
          accountRef: affectedAccountRef,
          scopeClass: AgentConnectorScopeClass.read,
        ),
        error:
            'Calendar availability lookup failed: $errorType.'
            '${connectorSyncFailureHint(error.type)}',
      );
    }

    final availability = findAgentCalendarAvailability(
      rangeStart: startTime,
      rangeEnd: endTime,
      duration: duration,
      busyBlocks: busyBlocks,
      workingHours: workingHours,
      step: Duration(minutes: stepMinutes),
      maxCandidates: maxCandidates,
      maxConflicts: maxConflicts,
    );

    return AgentCapabilityResult.ok({
      'provider': ConnectorProviderType.googleCalendar.storageValue,
      'range_start': startTime.toUtc().toIso8601String(),
      'range_end': endTime.toUtc().toIso8601String(),
      'duration_minutes': durationMinutes,
      'timezone': timezone ?? 'UTC',
      'working_hours_applied': workingHours != null,
      'calendar_count': calendarAliasesSeen.length,
      'busy_interval_count': busyBlocks.length,
      'candidate_count': availability.slots.length,
      'conflict_count': availability.totalConflictCount,
      'returned_count': availability.slots.length,
      'has_more': hasMore,
      'truncated': availability.truncatedConflicts,
      'searched_account_count': searchedAccountCount,
      'candidate_slots': [
        for (final slot in availability.slots)
          {
            'start_time': slot.startTime.toUtc().toIso8601String(),
            'end_time': slot.endTime.toUtc().toIso8601String(),
            'duration_minutes': durationMinutes,
          },
      ],
      'conflicts': [
        for (final conflict in availability.conflicts)
          {
            'start_time': conflict.startTime.toUtc().toIso8601String(),
            'end_time': conflict.endTime.toUtc().toIso8601String(),
            'event_count': conflict.eventCount,
            'calendar_count': conflict.calendarIdAliases.length,
            'calendar_id_aliases': conflict.calendarIdAliases,
            'has_all_day': conflict.hasAllDay,
          },
      ],
    });
  }
}

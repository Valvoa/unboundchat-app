// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:http/http.dart' as http;

import '../../../../core/database/database.dart';
import '../../../agent/domain/agent_email_draft.dart';
import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../repositories/connector_metadata_repository.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';
import 'google_connector_gmail_message.dart';

final googleGmailDraftCreateClientProvider = Provider<GmailDraftCreateClient>((
  ref,
) {
  return GoogleGmailDraftCreateClient(
    clientFactory: ref.watch(googleConnectorClientFactoryProvider),
    metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
  );
});

abstract interface class GmailDraftCreateClient {
  Future<GmailDraftCreateValidationResult> validateCreateDraft(
    GmailDraftCreateRequest request,
  );

  Future<GmailDraftCreateResult> createDraft(
    GmailDraftCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });
}

class GoogleGmailDraftCreateClient implements GmailDraftCreateClient {
  const GoogleGmailDraftCreateClient({
    required GoogleConnectorClientFactory clientFactory,
    required ConnectorMetadataRepository metadataRepository,
  }) : _clientFactory = clientFactory,
       _metadataRepository = metadataRepository;

  final GoogleConnectorClientFactory _clientFactory;
  final ConnectorMetadataRepository _metadataRepository;

  @override
  Future<GmailDraftCreateValidationResult> validateCreateDraft(
    GmailDraftCreateRequest request,
  ) async {
    final account = await _loadWritableGmailAccount(request.accountId);
    if (!account.ok) return account.toValidationResult();
    final normalized = request.draft.normalizedForSave();
    final validation = normalized.validate();
    if (!validation.isValid ||
        normalized.status != AgentEmailDraftStatus.ready) {
      return const GmailDraftCreateValidationResult.failed(
        GmailDraftCreateErrorType.invalidPayload,
      );
    }
    if (normalized.attachmentCount > 0) {
      return const GmailDraftCreateValidationResult.failed(
        GmailDraftCreateErrorType.unsupportedAttachments,
      );
    }
    return GmailDraftCreateValidationResult.ok(account: account.account);
  }

  @override
  Future<GmailDraftCreateResult> createDraft(
    GmailDraftCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return GmailDraftCreateResult.failed(
        GmailDraftCreateErrorType.transientNetwork,
      );
    }
    final validation = await validateCreateDraft(request);
    if (!validation.ok) {
      return GmailDraftCreateResult.failed(validation.errorType!);
    }

    GoogleConnectorAuthorizedApi<google_gmail.GmailApi>? authorized;
    try {
      final account = validation.account!;
      authorized = await _clientFactory.gmailApi(
        operations: const [GoogleConnectorOperation.gmailDraftCreate],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return GmailDraftCreateResult.failed(
          GmailDraftCreateErrorType.transientNetwork,
        );
      }
      final normalized = request.draft.normalizedForSave();
      await abortGoogleConnectorOperationOnCancellation(
        operation: authorized.api.users.drafts.create(
          google_gmail.Draft(
            message: google_gmail.Message(raw: rawGmailMimeMessage(normalized)),
          ),
          'me',
          $fields: 'id,message/id',
        ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      return GmailDraftCreateResult.ok({
        'status': 'executed',
        'action_type': 'gmail_draft_create',
        'provider': ConnectorProviderType.gmail.storageValue,
        'account_id': account.id,
        'recipient_count': normalized.recipientCount,
        'attachment_count': normalized.attachmentCount,
        'content_char_count': normalized.body.length,
        'draft_status': AgentEmailDraftStatus.providerDraftCreated.jsonName,
      });
    } catch (error) {
      return GmailDraftCreateResult.failed(_errorType(error));
    } finally {
      authorized?.close();
    }
  }

  Future<_GmailAccountLoadResult> _loadWritableGmailAccount(
    int accountId,
  ) async {
    if (accountId <= 0) {
      return const _GmailAccountLoadResult.error(
        GmailDraftCreateErrorType.invalidTarget,
      );
    }
    final account = await _metadataRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null) {
      return const _GmailAccountLoadResult.error(
        GmailDraftCreateErrorType.notConnected,
      );
    }
    if (ConnectorProviderType.fromStorageValue(account.provider) !=
        ConnectorProviderType.gmail) {
      return const _GmailAccountLoadResult.error(
        GmailDraftCreateErrorType.invalidTarget,
      );
    }
    if (account.status != ConnectorAccountStatuses.connected) {
      return const _GmailAccountLoadResult.error(
        GmailDraftCreateErrorType.notConnected,
      );
    }
    if (!hasRequiredGoogleConnectorScopes(
      grantedScopes: _decodeScopes(account.grantedScopesJson),
      operation: GoogleConnectorOperation.gmailDraftCreate,
    )) {
      return const _GmailAccountLoadResult.error(
        GmailDraftCreateErrorType.scopeMissing,
      );
    }
    return _GmailAccountLoadResult.ok(account);
  }
}

class GmailDraftCreateRequest {
  const GmailDraftCreateRequest({required this.accountId, required this.draft});

  final int accountId;
  final AgentEmailDraft draft;
}

enum GmailDraftCreateErrorType {
  notConnected,
  scopeMissing,
  invalidTarget,
  invalidPayload,
  unsupportedAttachments,
  transientNetwork,
  providerError;

  String get storageValue {
    return switch (this) {
      GmailDraftCreateErrorType.notConnected => 'not_connected',
      GmailDraftCreateErrorType.scopeMissing => 'scope_missing',
      GmailDraftCreateErrorType.invalidTarget => 'invalid_target',
      GmailDraftCreateErrorType.invalidPayload => 'invalid_payload',
      GmailDraftCreateErrorType.unsupportedAttachments =>
        'unsupported_attachments',
      GmailDraftCreateErrorType.transientNetwork => 'transient_network',
      GmailDraftCreateErrorType.providerError => 'provider_error',
    };
  }
}

class GmailDraftCreateValidationResult {
  const GmailDraftCreateValidationResult._({
    required this.ok,
    this.errorType,
    this.account,
  });

  const GmailDraftCreateValidationResult.ok({ConnectorAccount? account})
    : this._(ok: true, account: account);

  const GmailDraftCreateValidationResult.failed(
    GmailDraftCreateErrorType errorType,
  ) : this._(ok: false, errorType: errorType);

  final bool ok;
  final GmailDraftCreateErrorType? errorType;
  final ConnectorAccount? account;
}

class GmailDraftCreateResult {
  const GmailDraftCreateResult({required this.data, this.errorType});

  factory GmailDraftCreateResult.ok(Map<String, dynamic> data) {
    return GmailDraftCreateResult(data: data);
  }

  factory GmailDraftCreateResult.failed(GmailDraftCreateErrorType errorType) {
    return GmailDraftCreateResult(
      data: {'status': 'failed', 'error_type': errorType.storageValue},
      errorType: errorType,
    );
  }

  final Map<String, dynamic> data;
  final GmailDraftCreateErrorType? errorType;

  bool get ok => errorType == null;
}

class _GmailAccountLoadResult {
  const _GmailAccountLoadResult.ok(this.account) : errorType = null;

  const _GmailAccountLoadResult.error(this.errorType) : account = null;

  final ConnectorAccount? account;
  final GmailDraftCreateErrorType? errorType;

  bool get ok => account != null;

  GmailDraftCreateValidationResult toValidationResult() {
    return ok
        ? GmailDraftCreateValidationResult.ok(account: account)
        : GmailDraftCreateValidationResult.failed(errorType!);
  }
}

GmailDraftCreateErrorType _errorType(Object error) {
  if (error is GoogleConnectorAuthException) {
    return switch (error.type) {
      GoogleConnectorAuthErrorType.notConnected =>
        GmailDraftCreateErrorType.notConnected,
      GoogleConnectorAuthErrorType.scopeMissing =>
        GmailDraftCreateErrorType.scopeMissing,
      GoogleConnectorAuthErrorType.transientNetwork =>
        GmailDraftCreateErrorType.transientNetwork,
      GoogleConnectorAuthErrorType.authUnavailable ||
      GoogleConnectorAuthErrorType.providerError ||
      GoogleConnectorAuthErrorType.userCancelled =>
        GmailDraftCreateErrorType.providerError,
    };
  }
  if (error is TimeoutException || error is http.ClientException) {
    return GmailDraftCreateErrorType.transientNetwork;
  }
  if (error is google_gmail.DetailedApiRequestError ||
      error is google_gmail.ApiRequestError) {
    return GmailDraftCreateErrorType.providerError;
  }
  return GmailDraftCreateErrorType.providerError;
}

List<String> _decodeScopes(String encoded) => decodeConnectorScopes(encoded);

// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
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

final googleGmailSendClientProvider = Provider<GmailSendClient>((ref) {
  return GoogleGmailSendClient(
    clientFactory: ref.watch(googleConnectorClientFactoryProvider),
    metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
  );
});

abstract interface class GmailSendClient {
  Future<GmailSendValidationResult> validateSend(GmailSendRequest request);

  Future<GmailSendResult> send(
    GmailSendRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });
}

class GoogleGmailSendClient implements GmailSendClient {
  const GoogleGmailSendClient({
    required GoogleConnectorClientFactory clientFactory,
    required ConnectorMetadataRepository metadataRepository,
  }) : _clientFactory = clientFactory,
       _metadataRepository = metadataRepository;

  final GoogleConnectorClientFactory _clientFactory;
  final ConnectorMetadataRepository _metadataRepository;

  @override
  Future<GmailSendValidationResult> validateSend(
    GmailSendRequest request,
  ) async {
    final account = await _loadWritableGmailAccount(request.accountId);
    if (!account.ok) return account.toValidationResult();
    final normalized = request.draft.normalizedForSave();
    final validation = normalized.validate();
    if (!validation.isValid ||
        normalized.status != AgentEmailDraftStatus.ready) {
      return const GmailSendValidationResult.failed(
        GmailSendErrorType.invalidPayload,
      );
    }
    if (normalized.attachmentCount > 0) {
      return const GmailSendValidationResult.failed(
        GmailSendErrorType.unsupportedAttachments,
      );
    }
    return GmailSendValidationResult.ok(account: account.account);
  }

  @override
  Future<GmailSendResult> send(
    GmailSendRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return GmailSendResult.failed(GmailSendErrorType.transientNetwork);
    }
    final validation = await validateSend(request);
    if (!validation.ok) return GmailSendResult.failed(validation.errorType!);

    GoogleConnectorAuthorizedApi<google_gmail.GmailApi>? authorized;
    try {
      final account = validation.account!;
      authorized = await _clientFactory.gmailApi(
        operations: const [GoogleConnectorOperation.gmailSend],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return GmailSendResult.failed(GmailSendErrorType.transientNetwork);
      }
      final normalized = request.draft.normalizedForSave();
      final message = await abortGoogleConnectorOperationOnCancellation(
        operation: authorized.api.users.messages.send(
          google_gmail.Message(raw: rawGmailMimeMessage(normalized)),
          'me',
          $fields: 'id,threadId',
        ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      final messageIdHash = _providerReferenceHash(message.id);
      return GmailSendResult.ok({
        'status': 'executed',
        'action_type': 'gmail_send',
        'provider': ConnectorProviderType.gmail.storageValue,
        'account_id': account.id,
        'recipient_count': normalized.recipientCount,
        'attachment_count': normalized.attachmentCount,
        'content_char_count': normalized.body.length,
        'draft_status': AgentEmailDraftStatus.sent.jsonName,
        'provider_message_id_hash': ?messageIdHash,
      });
    } catch (error) {
      return GmailSendResult.failed(_errorType(error));
    } finally {
      authorized?.close();
    }
  }

  Future<_GmailSendAccountLoadResult> _loadWritableGmailAccount(
    int accountId,
  ) async {
    if (accountId <= 0) {
      return const _GmailSendAccountLoadResult.error(
        GmailSendErrorType.invalidTarget,
      );
    }
    final account = await _metadataRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null) {
      return const _GmailSendAccountLoadResult.error(
        GmailSendErrorType.notConnected,
      );
    }
    if (ConnectorProviderType.fromStorageValue(account.provider) !=
        ConnectorProviderType.gmail) {
      return const _GmailSendAccountLoadResult.error(
        GmailSendErrorType.invalidTarget,
      );
    }
    if (account.status != ConnectorAccountStatuses.connected) {
      return const _GmailSendAccountLoadResult.error(
        GmailSendErrorType.notConnected,
      );
    }
    if (!hasRequiredGoogleConnectorScopes(
      grantedScopes: _decodeScopes(account.grantedScopesJson),
      operation: GoogleConnectorOperation.gmailSend,
    )) {
      return const _GmailSendAccountLoadResult.error(
        GmailSendErrorType.scopeMissing,
      );
    }
    return _GmailSendAccountLoadResult.ok(account);
  }
}

class GmailSendRequest {
  const GmailSendRequest({required this.accountId, required this.draft});

  final int accountId;
  final AgentEmailDraft draft;
}

enum GmailSendErrorType {
  notConnected,
  scopeMissing,
  invalidTarget,
  invalidPayload,
  unsupportedAttachments,
  transientNetwork,
  providerError,

  /// Gmail answered that it did not accept the message.
  providerRefused;

  /// Whether this failure proves that the message did not leave. The sign-in
  /// failures do not: both can be reported after Gmail has answered, when the
  /// account changed or the authorization had to be renewed.
  bool get provesUnsent => switch (this) {
    invalidTarget ||
    invalidPayload ||
    unsupportedAttachments ||
    providerRefused => true,
    notConnected || scopeMissing || transientNetwork || providerError => false,
  };

  String get storageValue {
    return switch (this) {
      GmailSendErrorType.notConnected => 'not_connected',
      GmailSendErrorType.scopeMissing => 'scope_missing',
      GmailSendErrorType.invalidTarget => 'invalid_target',
      GmailSendErrorType.invalidPayload => 'invalid_payload',
      GmailSendErrorType.unsupportedAttachments => 'unsupported_attachments',
      GmailSendErrorType.transientNetwork => 'transient_network',
      GmailSendErrorType.providerError ||
      GmailSendErrorType.providerRefused => 'provider_error',
    };
  }
}

class GmailSendValidationResult {
  const GmailSendValidationResult._({
    required this.ok,
    this.errorType,
    this.account,
  });

  const GmailSendValidationResult.ok({ConnectorAccount? account})
    : this._(ok: true, account: account);

  const GmailSendValidationResult.failed(GmailSendErrorType errorType)
    : this._(ok: false, errorType: errorType);

  final bool ok;
  final GmailSendErrorType? errorType;
  final ConnectorAccount? account;
}

class GmailSendResult {
  const GmailSendResult({required this.data, this.errorType});

  factory GmailSendResult.ok(Map<String, dynamic> data) {
    return GmailSendResult(data: data);
  }

  factory GmailSendResult.failed(GmailSendErrorType errorType) {
    return GmailSendResult(
      data: {'status': 'failed', 'error_type': errorType.storageValue},
      errorType: errorType,
    );
  }

  final Map<String, dynamic> data;
  final GmailSendErrorType? errorType;

  bool get ok => errorType == null;
}

class _GmailSendAccountLoadResult {
  const _GmailSendAccountLoadResult.ok(this.account) : errorType = null;

  const _GmailSendAccountLoadResult.error(this.errorType) : account = null;

  final ConnectorAccount? account;
  final GmailSendErrorType? errorType;

  bool get ok => account != null;

  GmailSendValidationResult toValidationResult() {
    return ok
        ? GmailSendValidationResult.ok(account: account)
        : GmailSendValidationResult.failed(errorType!);
  }
}

GmailSendErrorType _errorType(Object error) {
  if (error is GoogleConnectorAuthException) {
    return switch (error.type) {
      GoogleConnectorAuthErrorType.notConnected =>
        GmailSendErrorType.notConnected,
      GoogleConnectorAuthErrorType.scopeMissing =>
        GmailSendErrorType.scopeMissing,
      GoogleConnectorAuthErrorType.transientNetwork =>
        GmailSendErrorType.transientNetwork,
      GoogleConnectorAuthErrorType.authUnavailable ||
      GoogleConnectorAuthErrorType.providerError ||
      GoogleConnectorAuthErrorType.userCancelled =>
        GmailSendErrorType.providerError,
    };
  }
  if (error is TimeoutException || error is http.ClientException) {
    return GmailSendErrorType.transientNetwork;
  }
  if (error is google_gmail.DetailedApiRequestError) {
    final status = error.status ?? 0;
    // A request timeout (408) does not say whether the message was accepted.
    if (status >= 400 && status < 500 && status != 408) {
      return GmailSendErrorType.providerRefused;
    }
  }
  if (error is google_gmail.DetailedApiRequestError ||
      error is google_gmail.ApiRequestError) {
    return GmailSendErrorType.providerError;
  }
  return GmailSendErrorType.providerError;
}

String? _providerReferenceHash(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return sha256
      .convert(utf8.encode('gmail_message_reference_v1:$trimmed'))
      .toString();
}

List<String> _decodeScopes(String encoded) => decodeConnectorScopes(encoded);

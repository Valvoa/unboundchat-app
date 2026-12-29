// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/google_connector_consent_plan.dart';
import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../../domain/repositories/connector_repository.dart';
import '../repositories/connector_metadata_repository.dart';
import '../repositories/connector_repository.dart'
    show connectorRepositoryProvider;
import 'google_connector_auth_models.dart';
import 'google_connector_client_factory.dart';

final googleConnectorAccountServiceProvider =
    Provider<GoogleConnectorAccountService>((ref) {
      return GoogleConnectorAccountService(
        clientFactory: ref.watch(googleConnectorClientFactoryProvider),
        metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
        connectorRepository: ref.watch(connectorRepositoryProvider),
      );
    });

const googleConnectorSettingsOperations = <GoogleConnectorOperation>[
  GoogleConnectorOperation.driveMetadataList,
  GoogleConnectorOperation.driveContentRead,
  GoogleConnectorOperation.gmailMetadataList,
  GoogleConnectorOperation.gmailContentRead,
  GoogleConnectorOperation.calendarEventsRead,
  GoogleConnectorOperation.calendarListRead,
  GoogleConnectorOperation.contactsRead,
];

const googleConnectorAccountProviderTypes = <ConnectorProviderType>[
  ConnectorProviderType.googleDrive,
  ConnectorProviderType.gmail,
  ConnectorProviderType.googleCalendar,
  ConnectorProviderType.googleContacts,
];

final _knownGoogleConnectorScopes = <String>{
  for (final operation in GoogleConnectorOperation.values)
    ...operation.requiredScopes,
};

class GoogleConnectorAccountService {
  GoogleConnectorAccountService({
    required GoogleConnectorClientFactory clientFactory,
    required ConnectorMetadataRepository metadataRepository,
    required ConnectorRepository connectorRepository,
    DateTime Function()? now,
  }) : _clientFactory = clientFactory,
       _metadataRepository = metadataRepository,
       _connectorRepository = connectorRepository,
       _now = now ?? DateTime.now;

  static int _nextConsentOperationId = 0;

  final GoogleConnectorClientFactory _clientFactory;
  final ConnectorMetadataRepository _metadataRepository;
  final ConnectorRepository _connectorRepository;
  final DateTime Function() _now;

  /// Derives the confirmation from the very account snapshot shown in Settings.
  Future<GoogleConnectorConsentPlan> consentPlan({
    ConnectorAccountSummary? targetAccount,
    GoogleConnectorProduct? writeProduct,
  }) async {
    final target = targetAccount == null
        ? null
        : await _metadataRepository.getAccount(
            targetAccount.id,
            includeDisconnected: false,
          );
    final plan = GoogleConnectorConsentPlan(
      targetAccount: targetAccount,
      targetProviderAccountIdHash: target?.providerAccountIdHash,
      writeProduct: writeProduct,
      desktop: _clientFactory.usesDesktopOAuth,
    );
    await _verifyConsentPlan(plan, writeProduct);
    return plan;
  }

  Future<List<ConnectorAccountSummary>> connect({
    GoogleConnectorConsentPlan? plan,
    GoogleConnectorAuthMode mode = GoogleConnectorAuthMode.interactive,
  }) => _authorizeAndPersist(
    plan:
        plan ??
        GoogleConnectorConsentPlan(
          targetAccount: null,
          targetProviderAccountIdHash: null,
          writeProduct: null,
          desktop: _clientFactory.usesDesktopOAuth,
        ),
    writeProduct: null,
    mode: mode,
  );

  /// Renews exactly the account and scope set approved in the confirmation.
  Future<List<ConnectorAccountSummary>> reconnect(
    GoogleConnectorConsentPlan plan,
  ) {
    if (plan.targetAccountId == null) {
      throw const GoogleConnectorConsentException.stalePlan();
    }
    return connect(plan: plan);
  }

  /// Grants only the selected product's writes from the approved plan.
  Future<List<ConnectorAccountSummary>> grantWriteAccess({
    required GoogleConnectorProduct product,
    GoogleConnectorConsentPlan? plan,
    GoogleConnectorAuthMode mode = GoogleConnectorAuthMode.interactive,
  }) {
    if (googleConnectorWriteOperationsForProduct(product).isEmpty) {
      throw ArgumentError.value(product, 'product', 'has no write operations');
    }
    if (plan == null || plan.targetAccountId == null) {
      throw const GoogleConnectorConsentException.stalePlan();
    }
    return _authorizeAndPersist(plan: plan, writeProduct: product, mode: mode);
  }

  Future<String?> _verifyConsentPlan(
    GoogleConnectorConsentPlan plan,
    GoogleConnectorProduct? writeProduct,
  ) async {
    if (plan.writeProduct != writeProduct ||
        plan.desktop != _clientFactory.usesDesktopOAuth) {
      throw const GoogleConnectorConsentException.stalePlan();
    }
    final targetId = plan.targetAccountId;
    if (targetId == null) {
      if (writeProduct != null ||
          (await listAccounts()).any((row) => row.disconnectedAt == null)) {
        throw const GoogleConnectorConsentException.stalePlan();
      }
      return null;
    }
    final target = await _metadataRepository.getAccount(
      targetId,
      includeDisconnected: false,
    );
    if (target == null) {
      throw const GoogleConnectorConsentException.stalePlan();
    }
    final label =
        normalizeConnectorDisplayText(target.displayEmail, maxChars: 254) ??
        normalizeConnectorDisplayText(target.displayName, maxChars: 255);
    if (!plan.matchesTarget(
      accountUuid: target.accountUuid,
      providerAccountIdHash: target.providerAccountIdHash,
      label: label,
      lastAuthAt: target.lastAuthAt,
      grantedScopes: _decodeGrantedScopesJson(target.grantedScopesJson),
    )) {
      throw const GoogleConnectorConsentException.stalePlan();
    }
    return target.providerAccountIdHash;
  }

  Future<List<ConnectorAccountSummary>> _authorizeAndPersist({
    required GoogleConnectorConsentPlan plan,
    required GoogleConnectorProduct? writeProduct,
    required GoogleConnectorAuthMode mode,
  }) async {
    final operationId = ++_nextConsentOperationId;
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.authConnectorActionStarted,
      fields: {
        'phase': LogValue.token('consent_publication'),
        'operationId': LogValue.count(operationId),
      },
    );
    try {
      final summaries = await _clientFactory.withConsentPublication(
        () => _publishConsent(plan, writeProduct, mode),
        reportsAdmissionRefusal: true,
      );
      AppLogger.instance.event(
        LogEvents.authConnectorActionOk,
        fields: {
          'phase': LogValue.token('consent_publication'),
          'operationId': LogValue.count(operationId),
          'durationMs': LogValue.elapsed(elapsed.elapsed),
        },
      );
      return summaries;
    } catch (error) {
      final safeError =
          error is GoogleConnectorAuthException ||
              error is GoogleConnectorOperationCancelledException ||
              error is LocalDataWorkAdmissionException
          ? error
          : const GoogleConnectorAuthException(
              type: GoogleConnectorAuthErrorType.providerError,
            );
      final cancelled =
          error is GoogleConnectorOperationCancelledException ||
          (error is GoogleConnectorAuthException &&
              error.type == GoogleConnectorAuthErrorType.userCancelled);
      AppLogger.instance.event(
        cancelled
            ? LogEvents.authConnectorActionCancelled
            : LogEvents.authConnectorActionFailed,
        fields: {
          'phase': LogValue.token('consent_publication'),
          'operationId': LogValue.count(operationId),
          'durationMs': LogValue.elapsed(elapsed.elapsed),
        },
        error: safeError,
      );
      rethrow;
    }
  }

  Future<List<ConnectorAccountSummary>> _publishConsent(
    GoogleConnectorConsentPlan plan,
    GoogleConnectorProduct? writeProduct,
    GoogleConnectorAuthMode mode,
  ) async {
    GoogleConnectorAuthorizedSession? session;
    Future<void> Function()? rollback;
    try {
      if (!mode.allowsUserInteraction) {
        throw const GoogleConnectorConsentException.stalePlan();
      }
      final expectedHash = await _verifyConsentPlan(plan, writeProduct);
      session = await _clientFactory.authorize(
        operations: plan.requestedOperations,
        mode: mode,
        expectedProviderAccountIdHash: expectedHash,
        bindingConsent: true,
      );
      final account = session.account;
      if (account == null) {
        throw GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.providerError,
          requiredScopes: session.requiredScopes,
        );
      }

      final lastAuthAt = _now();
      final authorizedSession = session;
      Future<List<ConnectorAccountSummary>> publish() async {
        if (await _verifyConsentPlan(plan, writeProduct) != expectedHash) {
          throw const GoogleConnectorConsentException.stalePlan();
        }
        authorizedSession.requireCurrent();
        final grantedScopes = _trustedGoogleScopes([
          ...authorizedSession.requiredScopes,
          if (!plan.desktop)
            ...await _storedScopesForAccountHash(account.providerAccountIdHash),
        ]);
        final summaries = <ConnectorAccountSummary>[];
        for (final provider in googleConnectorAccountProviderTypes) {
          final row = await _metadataRepository.upsertAccount(
            provider: provider.storageValue,
            providerAccountIdHash: account.providerAccountIdHash,
            displayEmail: account.displayEmail,
            displayName: account.displayName,
            status: ConnectorAccountStatuses.connected,
            grantedScopes: grantedScopes,
            lastAuthAt: lastAuthAt,
            disconnectedAt: null,
          );
          authorizedSession.requireCurrent();
          if (provider == ConnectorProviderType.googleDrive) {
            rollback = await _clientFactory.stageDesktopCredentials(
              row.accountUuid,
            );
          }
          final summary = await _connectorRepository.getAccount(row.id);
          if (summary != null) {
            summaries.add(_withGrantedScopes(summary, grantedScopes));
          }
        }
        authorizedSession.requireCurrent();
        return List<ConnectorAccountSummary>.unmodifiable(summaries);
      }

      return await (plan.desktop
          ? _clientFactory.withMetadataPublication(publish)
          : _metadataRepository.publishAccountsAtomically(publish));
    } catch (error, stack) {
      await rollback?.call();
      Error.throwWithStackTrace(error, stack);
    } finally {
      session?.close();
    }
  }

  Future<List<String>> _storedScopesForAccountHash(String hash) async {
    final scopes = <String>[];
    for (final provider in googleConnectorAccountProviderTypes) {
      final row = await _metadataRepository.getAccountByProviderHash(
        provider: provider.storageValue,
        providerAccountIdHash: hash,
      );
      if (row == null || row.disconnectedAt != null) continue;
      scopes.addAll(_decodeGrantedScopesJson(row.grantedScopesJson));
    }
    return scopes;
  }

  Future<List<ConnectorAccountSummary>> listAccounts() async {
    final summaries = <ConnectorAccountSummary>[];
    for (final provider in googleConnectorAccountProviderTypes) {
      final providerSummaries = await _connectorRepository.listAccounts(
        provider: provider,
      );
      for (final summary in providerSummaries) {
        summaries.add(
          _withGrantedScopes(summary, await _storedGrantedScopes(summary.id)),
        );
      }
    }
    return List.unmodifiable(summaries);
  }

  Future<void> disconnect() => _clientFactory.withConsentPublication(() async {
    try {
      await _clientFactory.disconnect();
    } on LocalDataWorkAdmissionCloseException {
      // Failed actual transport retirement cannot authorize local deletion.
      rethrow;
    } catch (error, stack) {
      // Remote revocation can fail while local credential deletion still runs.
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {'phase': LogValue.token('disconnect_revocation')},
        error: error is GoogleConnectorAuthException
            ? error
            : const GoogleConnectorAuthException(
                type: GoogleConnectorAuthErrorType.providerError,
              ),
        stackTrace: stack,
      );
    }

    final accounts = await listAccounts();
    Object? firstFailure;
    for (final account in accounts) {
      // Best-effort per account: one failed cleanup must not leave the
      // remaining accounts' secrets and cached metadata in place.
      try {
        await _connectorRepository.disconnectAccount(account.id);
      } catch (error) {
        firstFailure ??= error;
      }
    }
    if (firstFailure != null) {
      Error.throwWithStackTrace(firstFailure, StackTrace.current);
    }
  });

  Future<List<String>> _storedGrantedScopes(int accountId) async {
    final account = await _metadataRepository.getAccount(
      accountId,
      includeDisconnected: false,
    );
    if (account == null) return const [];
    return _decodeGrantedScopesJson(account.grantedScopesJson);
  }
}

List<String> _decodeGrantedScopesJson(String grantedScopesJson) {
  try {
    final decoded = jsonDecode(grantedScopesJson);
    if (decoded is! List) {
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {'phase': LogValue.token('decode_granted_scopes')},
      );
      return const [];
    }
    return _trustedGoogleScopes(decoded.whereType<String>());
  } on FormatException {
    AppLogger.instance.event(
      LogEvents.authConnectorActionFailed,
      fields: {'phase': LogValue.token('decode_granted_scopes')},
    );
    return const [];
  }
}

List<String> _trustedGoogleScopes(Iterable<String> scopes) {
  return List.unmodifiable(
    normalizeGoogleConnectorScopes(
      scopes,
    ).where(_knownGoogleConnectorScopes.contains),
  );
}

ConnectorAccountSummary _withGrantedScopes(
  ConnectorAccountSummary summary,
  List<String> grantedScopes,
) {
  return ConnectorAccountSummary(
    id: summary.id,
    accountUuid: summary.accountUuid,
    provider: summary.provider,
    status: summary.status,
    grantedScopes: grantedScopes,
    createdAt: summary.createdAt,
    updatedAt: summary.updatedAt,
    displayEmail: summary.displayEmail,
    displayName: summary.displayName,
    lastErrorType: summary.lastErrorType,
    lastAuthAt: summary.lastAuthAt,
    disconnectedAt: summary.disconnectedAt,
  );
}

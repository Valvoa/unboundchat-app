// SPDX-License-Identifier: MIT
import 'google_connector_scope_registry.dart';
import 'models/connector_models.dart';

/// The permissions shown for one account before interactive Google consent.
final class GoogleConnectorConsentPlan {
  factory GoogleConnectorConsentPlan({
    required ConnectorAccountSummary? targetAccount,
    required String? targetProviderAccountIdHash,
    required GoogleConnectorProduct? writeProduct,
    required bool desktop,
  }) {
    final previousScopes = normalizeGoogleConnectorScopes(
      targetAccount?.grantedScopes ?? const [],
    ).toSet();
    final reads = googleConnectorReadOperations;
    final writes = <GoogleConnectorOperation>[];
    final retainedWrites = <GoogleConnectorOperation>[];
    for (final group in googleConnectorScopeRegistry.where(
      (g) => g.isWriteOrSend,
    )) {
      if (group.product == writeProduct) {
        writes.add(group.operation);
      } else if (desktop && previousScopes.containsAll(group.requiredScopes)) {
        writes.add(group.operation);
        retainedWrites.add(group.operation);
      }
    }
    final operations = [...reads, ...writes];
    return GoogleConnectorConsentPlan._(
      targetAccountId: targetAccount?.id,
      targetAccountLabel:
          targetAccount?.displayEmail ?? targetAccount?.displayName,
      targetAccountUuid: targetAccount?.accountUuid,
      targetProviderAccountIdHash: targetProviderAccountIdHash,
      lastAuthAt: targetAccount?.lastAuthAt,
      writeProduct: writeProduct,
      desktop: desktop,
      previousScopes: Set.unmodifiable(previousScopes),
      requestedOperations: List.unmodifiable(operations),
      newlyRequested: List.unmodifiable(
        operations.where(
          (operation) => !previousScopes.containsAll(operation.requiredScopes),
        ),
      ),
      alreadyAllowed: List.unmodifiable(
        operations.where(
          (operation) => previousScopes.containsAll(operation.requiredScopes),
        ),
      ),
      retainedWrites: List.unmodifiable(retainedWrites),
    );
  }

  const GoogleConnectorConsentPlan._({
    required this.targetAccountId,
    required this.targetAccountLabel,
    required String? targetAccountUuid,
    required String? targetProviderAccountIdHash,
    required DateTime? lastAuthAt,
    required this.writeProduct,
    required this.desktop,
    required this.previousScopes,
    required this.requestedOperations,
    required this.newlyRequested,
    required this.alreadyAllowed,
    required this.retainedWrites,
  }) : _targetAccountUuid = targetAccountUuid,
       _targetProviderAccountIdHash = targetProviderAccountIdHash,
       _lastAuthAt = lastAuthAt;

  final int? targetAccountId;
  final String? targetAccountLabel;
  final String? _targetAccountUuid;
  final String? _targetProviderAccountIdHash;
  final DateTime? _lastAuthAt;
  final GoogleConnectorProduct? writeProduct;
  final bool desktop;
  final Set<String> previousScopes;
  final List<GoogleConnectorOperation> requestedOperations;
  final List<GoogleConnectorOperation> newlyRequested;
  final List<GoogleConnectorOperation> alreadyAllowed;
  final List<GoogleConnectorOperation> retainedWrites;

  List<String> get requestedScopes =>
      requiredGoogleConnectorScopesForOperations(requestedOperations);

  bool matchesTarget({
    required String accountUuid,
    required String providerAccountIdHash,
    required String? label,
    required DateTime? lastAuthAt,
    required Iterable<String> grantedScopes,
  }) {
    final scopes = grantedScopes.toSet();
    return accountUuid == _targetAccountUuid &&
        providerAccountIdHash == _targetProviderAccountIdHash &&
        label == targetAccountLabel &&
        lastAuthAt == _lastAuthAt &&
        scopes.length == previousScopes.length &&
        scopes.containsAll(previousScopes);
  }
}

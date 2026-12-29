// SPDX-License-Identifier: MIT
import '../../core/local_data/local_data_identity.dart';
import '../../core/privacy/ai_transfer_operation.dart';
import 'ai_transfer_consent_scope.dart';
import 'ai_transfer_consent_store.dart';

export 'ai_transfer_consent_scope.dart';

/// No default allow, including while storage is loading or unavailable.
enum AiTransferConsentStatus {
  unconfigured,
  loading,
  denied,
  allowed,
  failed,
  closed,
}

/// An opaque, single-use review ticket, bound to this service/configuration.
final class AiTransferConsentReview {
  AiTransferConsentReview._(
    this._owner,
    this.scope,
    this._generation,
    this._epoch,
  );
  final AiTransferConsentService _owner;
  final AiTransferConsentScope scope;
  final int _generation;
  final int _epoch;
  bool _used = false;
}

/// Opaque successful durable check, valid only until the next authority change.
final class AiTransferConsentPermit {
  AiTransferConsentPermit._(
    this._owner,
    this.scope,
    this._generation,
    this._epoch,
  );
  final AiTransferConsentService _owner;
  final AiTransferConsentScope scope;
  final int _generation;
  final int _epoch;
}

/// Immutable operation lifetime captured before asynchronous content preparation.
/// It cannot be reacquired from a new account client or survive A→B→A rebuilds.
final class AiTransferConsentOperation implements AiTransferOperation {
  AiTransferConsentOperation._(this._owner, this._generation, this._epoch);
  final AiTransferConsentService _owner;
  final int _generation;
  final int _epoch;

  /// Verifies an opaque operation without exposing its policy or payload.
  bool isCurrentFor(LocalDataIdentity identity) =>
      _owner.identity == identity && _owner.isOperationCurrent(this);
}

/// Device-local permission policy shared by disclosure and final admission.
/// Callers must configure the current processing generation before admission
/// and recheck after user interaction. No payload or credentials are accepted.
final class AiTransferConsentService {
  AiTransferConsentService({
    required this.identity,
    required this.store,
    required bool Function() identityIsCurrent,
  }) : _identityIsCurrent = identityIsCurrent;

  final LocalDataIdentity identity;
  final AiTransferConsentStore store;
  final bool Function() _identityIsCurrent;
  String? _configuration;
  int _generation = 0;
  int _operation = 0;
  bool _closed = false;
  AiTransferConsentStatus _status = AiTransferConsentStatus.unconfigured;
  AiTransferConsentStatus get status => _status;

  /// Changing the consent-policy version invalidates pending reviews and
  /// prior durable grants. Concurrent request routes use scope.routingContext.
  void configure(String generation) {
    if (_closed) throw StateError('Consent service closed');
    if (generation.isEmpty || generation.length > 128) {
      throw ArgumentError('Invalid consent configuration');
    }
    if (_configuration == generation) return;
    _configuration = generation;
    _generation++;
    _operation++;
    _status = AiTransferConsentStatus.denied;
  }

  /// Fence pending reviews/live checks after a client credential changes,
  /// without revoking permission to share with the same recipients.
  void invalidatePendingReviews() {
    if (_closed) return;
    _generation++;
    _operation++;
    _status = AiTransferConsentStatus.denied;
  }

  bool _matches(AiTransferConsentScope scope) =>
      !_closed &&
      _identityIsCurrent() &&
      store.available(identity) &&
      _configuration != null &&
      scope.configurationGeneration == _configuration;

  AiTransferConsentOperation beginOperation({
    LocalDataIdentity? expectedIdentity,
  }) {
    if (_closed ||
        !_identityIsCurrent() ||
        _configuration == null ||
        !store.available(identity) ||
        (expectedIdentity != null && expectedIdentity != identity)) {
      throw StateError('AI transfer operation context unavailable');
    }
    return AiTransferConsentOperation._(
      this,
      _generation,
      store.epoch(identity),
    );
  }

  bool isOperationCurrent(AiTransferConsentOperation operation) =>
      identical(operation._owner, this) &&
      !_closed &&
      _identityIsCurrent() &&
      operation._generation == _generation &&
      operation._epoch == store.epoch(identity) &&
      store.available(identity) &&
      _configuration != null;

  /// Capture before showing a disclosure. A grant cannot be manufactured by
  /// another service, reused after revocation, or reused after configuration change.
  AiTransferConsentReview beginReview(AiTransferConsentScope scope) {
    if (!_matches(scope)) throw StateError('Consent context unavailable');
    return AiTransferConsentReview._(
      this,
      scope,
      _generation,
      store.epoch(identity),
    );
  }

  bool _current(AiTransferConsentReview review) =>
      identical(review._owner, this) &&
      _matches(review.scope) &&
      review._generation == _generation &&
      review._epoch == store.epoch(identity);

  Future<bool> approve(AiTransferConsentReview review) async {
    if (review._used || !_current(review)) return false;
    review._used = true;
    final operation = ++_operation;
    _status = AiTransferConsentStatus.loading;
    try {
      final saved = await store.grant(
        identity,
        review.scope,
        () => _current(review),
      );
      final allowed = saved && _current(review);
      _settle(
        operation,
        allowed
            ? AiTransferConsentStatus.allowed
            : AiTransferConsentStatus.denied,
      );
      return allowed;
    } catch (error) {
      _settle(operation, AiTransferConsentStatus.failed);
      rethrow;
    }
  }

  /// Every check consults the durable record; status alone is never authority.
  Future<bool> isAllowed(AiTransferConsentScope scope) async {
    if (!_matches(scope)) return false;
    final generation = _generation;
    final epoch = store.epoch(identity);
    final operation = ++_operation;
    _status = AiTransferConsentStatus.loading;
    try {
      final found = await store.contains(identity, scope.fingerprint);
      final allowed =
          found &&
          _matches(scope) &&
          generation == _generation &&
          epoch == store.epoch(identity);
      _settle(
        operation,
        allowed
            ? AiTransferConsentStatus.allowed
            : AiTransferConsentStatus.denied,
      );
      return allowed;
    } catch (error) {
      _settle(operation, AiTransferConsentStatus.failed);
      rethrow;
    }
  }

  /// Admits only a subset of categories the user explicitly reviewed for this
  /// recipient, purpose and route. Durable records remain exact review scopes.
  Future<bool> allowsTransfer(AiTransferConsentScope request) async {
    if (!_matches(request)) return false;
    final generation = _generation;
    final epoch = store.epoch(identity);
    final operation = ++_operation;
    _status = AiTransferConsentStatus.loading;
    try {
      final scopes = await store.list(identity);
      final allowed =
          _matches(request) &&
          generation == _generation &&
          epoch == store.epoch(identity) &&
          scopes.any(
            (saved) =>
                saved.destination == request.destination &&
                saved.purpose == request.purpose &&
                saved.disclosureRevision == request.disclosureRevision &&
                saved.configurationGeneration ==
                    request.configurationGeneration &&
                saved.routingContext == request.routingContext &&
                saved.recipientFingerprint == request.recipientFingerprint &&
                saved.data.containsAll(request.data),
          );
      _settle(
        operation,
        allowed
            ? AiTransferConsentStatus.allowed
            : AiTransferConsentStatus.denied,
      );
      return allowed;
    } catch (error) {
      _settle(operation, AiTransferConsentStatus.failed);
      rethrow;
    }
  }

  /// Capture durable admission and its revocation epoch for synchronous use
  /// immediately after any final asynchronous client-authority checks.
  Future<AiTransferConsentPermit?> admissionPermit(
    AiTransferConsentScope scope,
  ) async {
    final generation = _generation;
    final epoch = store.epoch(identity);
    if (!await allowsTransfer(scope)) return null;
    final permit = AiTransferConsentPermit._(this, scope, generation, epoch);
    return isPermitCurrent(permit) ? permit : null;
  }

  bool isPermitCurrent(AiTransferConsentPermit permit) =>
      identical(permit._owner, this) &&
      _matches(permit.scope) &&
      permit._generation == _generation &&
      permit._epoch == store.epoch(identity);

  /// Hermes queues bind this exact durable approval instance. Revocation and a
  /// later new approval produce a different ID even after a process restart.
  /// An ordinary legacy permission remains useful but has no queue authority.
  Future<String?> grantInstanceId(
    AiTransferConsentScope scope,
    AiTransferConsentOperation operation,
  ) async {
    if (!isOperationCurrent(operation) || !_matches(scope)) return null;
    final instanceId = await store.grantInstanceId(identity, scope.fingerprint);
    return isOperationCurrent(operation) && _matches(scope) ? instanceId : null;
  }

  /// Saved scopes remain inspectable even after their configuration is removed.
  Future<List<AiTransferConsentScope>> savedScopes() async {
    if (_closed || !_identityIsCurrent()) {
      throw StateError('Consent context unavailable');
    }
    final generation = _generation;
    final scopes = await store.list(identity);
    if (_closed || !_identityIsCurrent() || generation != _generation) {
      throw StateError('Consent context changed');
    }
    return scopes;
  }

  Future<void> revoke({AiTransferConsentScope? scope}) async {
    if (_closed || !_identityIsCurrent()) {
      throw StateError('Consent context unavailable');
    }
    _generation++;
    final operation = ++_operation;
    _status = AiTransferConsentStatus.denied;
    try {
      await store.revoke(identity, fingerprint: scope?.fingerprint);
    } catch (error) {
      _settle(operation, AiTransferConsentStatus.failed);
      rethrow;
    }
  }

  void _settle(int operation, AiTransferConsentStatus status) {
    if (!_closed && operation == _operation) _status = status;
  }

  void close() {
    _closed = true;
    _generation++;
    _operation++;
    _status = AiTransferConsentStatus.closed;
  }
}

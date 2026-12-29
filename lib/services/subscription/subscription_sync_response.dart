// SPDX-License-Identifier: MIT
import 'subscription_status.dart';

/// The validated outcomes of a successful `sync-subscription` HTTP response.
sealed class SubscriptionSyncResponse {
  const SubscriptionSyncResponse();
}

/// A response carrying an owner-matching, structurally valid server snapshot.
final class SubscriptionSyncVerified extends SubscriptionSyncResponse {
  const SubscriptionSyncVerified(this.status, {this.serverNow});

  final SubscriptionStatus status;

  /// The server's own current time (UTC) when it answered, from the optional
  /// top-level `server_now_ms` envelope field; null when the server sent none.
  final DateTime? serverNow;
}

/// A successful response that intentionally carries no subscription snapshot.
final class SubscriptionSyncAcknowledgedWithoutPayload
    extends SubscriptionSyncResponse {
  const SubscriptionSyncAcknowledgedWithoutPayload();
}

/// A successful HTTP response whose envelope or snapshot violates the contract.
final class SubscriptionSyncMalformed extends SubscriptionSyncResponse {
  const SubscriptionSyncMalformed(this.shape, this.state);

  final SubscriptionSyncResponseShape shape;
  final SubscriptionSyncResponseState state;
}

/// Privacy-safe location of a response-contract violation.
enum SubscriptionSyncResponseShape { envelope, subscription }

/// Privacy-safe classification of a response-contract violation.
enum SubscriptionSyncResponseState {
  wrongType,
  missingRequiredField,
  wrongFieldType,
  invalidFieldValue,
  malformedTimestamp,
  ownerMismatch,
}

/// Validates the Edge Function envelope before constructing the domain model.
abstract final class SubscriptionSyncResponseParser {
  static SubscriptionSyncResponse parse(
    Object? data, {
    required String expectedUserId,
  }) {
    if (data == null) {
      return const SubscriptionSyncAcknowledgedWithoutPayload();
    }
    if (data is! Map) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.envelope,
        SubscriptionSyncResponseState.wrongType,
      );
    }

    final rawSubscription = data['subscription'];
    if (rawSubscription == null) {
      return const SubscriptionSyncAcknowledgedWithoutPayload();
    }
    if (rawSubscription is! Map) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.wrongType,
      );
    }

    final subscription = <String, dynamic>{};
    for (final entry in rawSubscription.entries) {
      final key = entry.key;
      if (key is! String) {
        return const SubscriptionSyncMalformed(
          SubscriptionSyncResponseShape.subscription,
          SubscriptionSyncResponseState.wrongFieldType,
        );
      }
      subscription[key] = entry.value;
    }

    if (!subscription.containsKey('user_id') ||
        !subscription.containsKey('is_pro') ||
        !subscription.containsKey('plan_id') ||
        !subscription.containsKey('status')) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.missingRequiredField,
      );
    }

    final owner = subscription['user_id'];
    if (owner is! String) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.wrongFieldType,
      );
    }
    if (owner != expectedUserId) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.ownerMismatch,
      );
    }

    final isPro = subscription['is_pro'];
    final planId = subscription['plan_id'];
    final status = subscription['status'];
    if (isPro is! bool || planId is! String || status is! String) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.wrongFieldType,
      );
    }
    if (planId.isEmpty || !_statusValues.contains(status)) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.invalidFieldValue,
      );
    }

    for (final field in _timestampFields) {
      final value = subscription[field];
      if (value != null &&
          (value is! String || DateTime.tryParse(value) == null)) {
        return const SubscriptionSyncMalformed(
          SubscriptionSyncResponseShape.subscription,
          SubscriptionSyncResponseState.malformedTimestamp,
        );
      }
    }

    for (final field in _optionalBooleanFields) {
      final value = subscription[field];
      if (value != null && value is! bool) {
        return const SubscriptionSyncMalformed(
          SubscriptionSyncResponseShape.subscription,
          SubscriptionSyncResponseState.wrongFieldType,
        );
      }
    }
    for (final field in _optionalStringFields) {
      final value = subscription[field];
      if (value != null && value is! String) {
        return const SubscriptionSyncMalformed(
          SubscriptionSyncResponseShape.subscription,
          SubscriptionSyncResponseState.wrongFieldType,
        );
      }
    }

    final observedAtMs = subscription['revenuecat_observed_at_ms'];
    if (observedAtMs != null && (observedAtMs is! int || observedAtMs <= 0)) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.subscription,
        SubscriptionSyncResponseState.malformedTimestamp,
      );
    }

    return _verified(subscription, data['server_now_ms']);
  }

  /// Applies the optional top-level `server_now_ms` to a valid snapshot.
  static SubscriptionSyncResponse _verified(
    Map<String, dynamic> subscription,
    Object? serverNowMs,
  ) {
    final status = SubscriptionStatus.fromJson(subscription);
    if (serverNowMs == null) return SubscriptionSyncVerified(status);
    if (serverNowMs is! int || serverNowMs <= 0) {
      return const SubscriptionSyncMalformed(
        SubscriptionSyncResponseShape.envelope,
        SubscriptionSyncResponseState.malformedTimestamp,
      );
    }
    return SubscriptionSyncVerified(
      status,
      serverNow: DateTime.fromMillisecondsSinceEpoch(serverNowMs, isUtc: true),
    );
  }
}

const _statusValues = {
  'none',
  'active',
  'cancelled',
  'expired',
  'grace_period',
};

const _timestampFields = {
  'subscription_expires_at',
  'subscription_started_at',
  'promo_access_expires_at',
  'trial_started_at',
  'trial_expires_at',
  'billing_verified_at',
};

const _optionalBooleanFields = {'auto_renew_enabled', 'has_promo_access'};

const _optionalStringFields = {
  'original_purchase_platform',
  'revenuecat_app_user_id',
  'promo_access_reason',
  'trial_platform',
  'billing_source',
  'revenuecat_product_id',
  'revenuecat_entitlement_id',
  'revenuecat_environment',
};

// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/errors/exceptions.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/subscription/revenuecat_service.dart';
import '../../services/subscription/subscription_providers.dart';
import '../../services/subscription/subscription_status.dart';

export '../../services/subscription/revenuecat_service.dart'
    show PurchaseLinkResult;

enum CloudAccountPhase { offer, working, unknown, failed, otherAccount, done }

class CloudAccountLinkState {
  const CloudAccountLinkState(this.phase, {this.deviceStatus});
  final CloudAccountPhase phase;
  // Presentation only: never publishes old-device evidence as account authority.
  final SubscriptionStatus? deviceStatus;
}

final cloudAccountCaptureProvider = Provider<Future<void> Function()>(
  (ref) => ref.read(revenueCatServiceProvider).captureDeviceProPurchase,
);
final cloudAccountConfirmProvider =
    Provider<Future<PurchaseLinkResult> Function()>(
      (ref) =>
          () => ref.read(revenueCatServiceProvider).linkPurchaseToAccount(),
    );
final cloudAccountLinkProvider =
    NotifierProvider<CloudAccountLinkController, CloudAccountLinkState>(
      CloudAccountLinkController.new,
    );

class CloudAccountLinkController extends Notifier<CloudAccountLinkState> {
  @override
  CloudAccountLinkState build() =>
      const CloudAccountLinkState(CloudAccountPhase.offer);

  void _set(
    CloudAccountPhase phase, {
    SubscriptionStatus? deviceStatus,
    Object? error,
  }) {
    AppLogger.instance.event(
      phase == CloudAccountPhase.failed
          ? LogEvents.subscriptionLinkFailed
          : phase == CloudAccountPhase.unknown && error is TimeoutException
          ? LogEvents.subscriptionLinkTimedOut
          : LogEvents.subscriptionCloudAccountObserved,
      fields: {
        'state': LogValue.name(phase),
        if (phase == CloudAccountPhase.failed ||
            phase == CloudAccountPhase.unknown ||
            phase == CloudAccountPhase.otherAccount) ...{
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            phase == CloudAccountPhase.otherAccount
                ? AppErrorCode.subscriptionPurchaseOtherAccount
                : phase == CloudAccountPhase.unknown
                ? AppErrorCode.subscriptionPurchaseOwnershipUnknown
                : AppErrorCode.subscriptionPurchaseLinkFailed,
          ),
        },
      },
    );
    state = CloudAccountLinkState(
      phase,
      deviceStatus: deviceStatus ?? state.deviceStatus,
    );
  }

  Future<bool> capture(SubscriptionStatus deviceStatus) async {
    _set(CloudAccountPhase.offer, deviceStatus: deviceStatus);
    try {
      await bounded(
        Future<void>.sync(ref.read(cloudAccountCaptureProvider)),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.subscriptionLinkTimedOut,
        failureCode: AppErrorCode.subscriptionPurchaseLinkFailed,
      );
      return true;
      // log-hygiene: ignore _set records the typed terminal state and error.
    } catch (error) {
      _set(
        error is TimeoutException
            ? CloudAccountPhase.unknown
            : CloudAccountPhase.failed,
        error: error,
      );
      return false;
    }
  }

  Future<PurchaseLinkResult> link() async {
    final userId = ref.read(currentUserProvider)?.id;
    _set(CloudAccountPhase.working);
    try {
      final result = await ref.read(cloudAccountConfirmProvider)();
      if (!ref.mounted) return PurchaseLinkResult.unknown;
      if (userId == null || ref.read(currentUserProvider)?.id != userId) {
        _set(CloudAccountPhase.unknown);
        return PurchaseLinkResult.unknown;
      }
      _set(switch (result) {
        PurchaseLinkResult.done => CloudAccountPhase.done,
        PurchaseLinkResult.unknown => CloudAccountPhase.unknown,
        PurchaseLinkResult.failed => CloudAccountPhase.failed,
        PurchaseLinkResult.otherAccount => CloudAccountPhase.otherAccount,
      });
      if (result == PurchaseLinkResult.done) {
        ref.invalidate(subscriptionStatusProvider);
        ref.invalidate(subscriptionLinkedProvider);
      }
      return result;
      // log-hygiene: ignore _set records the typed terminal state and error.
    } catch (error) {
      _set(
        error is TimeoutException
            ? CloudAccountPhase.unknown
            : CloudAccountPhase.failed,
        error: error,
      );
      return error is TimeoutException
          ? PurchaseLinkResult.unknown
          : PurchaseLinkResult.failed;
    }
  }

  void routeFailed(Object error) =>
      _set(CloudAccountPhase.failed, error: error);
}

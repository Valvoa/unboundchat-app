// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const subscriptionSyncStarted = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionSyncOk = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionSyncTimedOut = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshStarted = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshOk = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshDegraded = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshTimedOut = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshCancelled = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshBlocked = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionRestoreTimedOut = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionRestoreFailed = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionManagementUnavailable = LogEvent(
  LogSubsystem.subscription,
  'open_management',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionDeviceRegistrationCheckTimedOut = LogEvent(
  LogSubsystem.subscription,
  'device_registration_check',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionDeviceRegistrationTimedOut = LogEvent(
  LogSubsystem.subscription,
  'device_registration',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionDeviceListTimedOut = LogEvent(
  LogSubsystem.subscription,
  'device_list',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionDeviceDeactivationTimedOut = LogEvent(
  LogSubsystem.subscription,
  'device_deactivation',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionDeviceDeactivationFailed = LogEvent(
  LogSubsystem.subscription,
  'device_deactivation',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDeviceTouchTimedOut = LogEvent(
  LogSubsystem.subscription,
  'device_touch',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionCloudAccountObserved = LogEvent(
  LogSubsystem.subscription,
  'cloud_account',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionLinkTimedOut = LogEvent(
  LogSubsystem.subscription,
  'link_subscription',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionLinkFailed = LogEvent(
  LogSubsystem.subscription,
  'link_subscription',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionPurchaseGateFailed = LogEvent(
  LogSubsystem.subscription,
  'purchase_gate',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionTrialStartFailed = LogEvent(
  LogSubsystem.subscription,
  'trial_start',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionPurchaseFailed = LogEvent(
  LogSubsystem.subscription,
  'purchase',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDesktopSignInFailed = LogEvent(
  LogSubsystem.subscription,
  'desktop_sign_in',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDesktopCheckoutFailed = LogEvent(
  LogSubsystem.subscription,
  'desktop_checkout',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDesktopCheckoutBlocked = LogEvent(
  LogSubsystem.subscription,
  'desktop_checkout',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionDesktopPurchasePollTimedOut = LogEvent(
  LogSubsystem.subscription,
  'desktop_purchase_poll',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionDesktopPurchasePollFailed = LogEvent(
  LogSubsystem.subscription,
  'desktop_purchase_poll',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionStoreOpenFailed = LogEvent(
  LogSubsystem.subscription,
  'store_open',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionStatusLoadFailed = LogEvent(
  LogSubsystem.subscription,
  'status_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionSyncResponseDegraded = LogEvent(
  LogSubsystem.subscription,
  'sync_response',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionIdentityLookupDegraded = LogEvent(
  LogSubsystem.subscription,
  'identity_lookup',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionLinkOk = LogEvent(
  LogSubsystem.subscription,
  'link_subscription',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionTipProductsLoadFailed = LogEvent(
  LogSubsystem.subscription,
  'tip_products_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionTipPurchaseFailed = LogEvent(
  LogSubsystem.subscription,
  'tip_purchase',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionTipProductsLoadBlocked = LogEvent(
  LogSubsystem.subscription,
  'tip_products_load',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionTipProductsLoadOk = LogEvent(
  LogSubsystem.subscription,
  'tip_products_load',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionTipProductsLoadDegraded = LogEvent(
  LogSubsystem.subscription,
  'tip_products_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionTipPurchaseBlocked = LogEvent(
  LogSubsystem.subscription,
  'tip_purchase',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionTipPurchaseStarted = LogEvent(
  LogSubsystem.subscription,
  'tip_purchase',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionTipPurchaseOk = LogEvent(
  LogSubsystem.subscription,
  'tip_purchase',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionTipPurchaseObserved = LogEvent(
  LogSubsystem.subscription,
  'tip_purchase',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionAccountDeletionStatusDegraded = LogEvent(
  LogSubsystem.subscription,
  'account_deletion_status',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionDesktopCheckoutStarted = LogEvent(
  LogSubsystem.subscription,
  'desktop_checkout',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionDesktopEntitlementTrace = LogEvent(
  LogSubsystem.subscription,
  'desktop_entitlement',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionDesktopEntitlementOk = LogEvent(
  LogSubsystem.subscription,
  'desktop_entitlement',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionDesktopEntitlementFailed = LogEvent(
  LogSubsystem.subscription,
  'desktop_entitlement',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDesktopPurchasePollStarted = LogEvent(
  LogSubsystem.subscription,
  'desktop_purchase_poll',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionDesktopPurchasePollOk = LogEvent(
  LogSubsystem.subscription,
  'desktop_purchase_poll',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionManagementUrlFailed = LogEvent(
  LogSubsystem.subscription,
  'management_url',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDeviceRegistrationOk = LogEvent(
  LogSubsystem.subscription,
  'device_registration',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionDeviceListFailed = LogEvent(
  LogSubsystem.subscription,
  'device_list',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDeviceDeactivationOk = LogEvent(
  LogSubsystem.subscription,
  'device_deactivation',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionDeviceTouchTrace = LogEvent(
  LogSubsystem.subscription,
  'device_touch',
  LogOutcome.trace,
  category: LogCategory.general,
);

/// This app session has no backend support for remote device sign-out.
const subscriptionDeviceSessionAvailabilityObserved = LogEvent(
  LogSubsystem.subscription,
  'device_session_availability',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionDeviceSessionProbeDegraded = LogEvent(
  LogSubsystem.subscription,
  'device_session_probe',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionDeviceNameTrace = LogEvent(
  LogSubsystem.subscription,
  'device_name',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionDowngradeTrace = LogEvent(
  LogSubsystem.subscription,
  'downgrade',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionDowngradeStarted = LogEvent(
  LogSubsystem.subscription,
  'downgrade',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionDowngradeOk = LogEvent(
  LogSubsystem.subscription,
  'downgrade',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionDowngradeActionOk = LogEvent(
  LogSubsystem.subscription,
  'downgrade_action',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionDowngradeActionFailed = LogEvent(
  LogSubsystem.subscription,
  'downgrade_action',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionRevenueCatInitializeTrace = LogEvent(
  LogSubsystem.subscription,
  'revenuecat_initialize',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionRevenueCatInitializeBlocked = LogEvent(
  LogSubsystem.subscription,
  'revenuecat_initialize',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionRevenueCatInitializeOk = LogEvent(
  LogSubsystem.subscription,
  'revenuecat_initialize',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionRevenueCatInitializeFailed = LogEvent(
  LogSubsystem.subscription,
  'revenuecat_initialize',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionRevenueCatOperationTrace = LogEvent(
  LogSubsystem.subscription,
  'revenuecat_operation',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionIdentityReconcileTrace = LogEvent(
  LogSubsystem.subscription,
  'identity_reconcile',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionIdentityReconcileFailed = LogEvent(
  LogSubsystem.subscription,
  'identity_reconcile',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionLinkBlocked = LogEvent(
  LogSubsystem.subscription,
  'link_subscription',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionLinkStarted = LogEvent(
  LogSubsystem.subscription,
  'link_subscription',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionLinkTrace = LogEvent(
  LogSubsystem.subscription,
  'link_subscription',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionUnlinkStarted = LogEvent(
  LogSubsystem.subscription,
  'unlink_subscription',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionUnlinkOk = LogEvent(
  LogSubsystem.subscription,
  'unlink_subscription',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionUnlinkFailed = LogEvent(
  LogSubsystem.subscription,
  'unlink_subscription',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionAnonymousIdentityFailed = LogEvent(
  LogSubsystem.subscription,
  'anonymous_identity',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionStatusUpdateTrace = LogEvent(
  LogSubsystem.subscription,
  'status_update',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionCustomerInfoRefreshFailed = LogEvent(
  LogSubsystem.subscription,
  'customer_info_refresh',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadFailed = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionPurchaseStarted = LogEvent(
  LogSubsystem.subscription,
  'purchase',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionPurchaseOk = LogEvent(
  LogSubsystem.subscription,
  'purchase',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionPurchaseCancelled = LogEvent(
  LogSubsystem.subscription,
  'purchase',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionRestoreStarted = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionRestoreOk = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionRestoreObserved = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionAuthTransitionFailed = LogEvent(
  LogSubsystem.subscription,
  'auth_transition',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionSourceDegraded = LogEvent(
  LogSubsystem.subscription,
  'source',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionDeviceRegistrationDegraded = LogEvent(
  LogSubsystem.subscription,
  'device_registration',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionAuthWorkDegraded = LogEvent(
  LogSubsystem.subscription,
  'auth_work',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionStatusDegraded = LogEvent(
  LogSubsystem.subscription,
  'status',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionSyncAccessObserved = LogEvent(
  LogSubsystem.subscription,
  'sync_access',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionDowngradeObserved = LogEvent(
  LogSubsystem.subscription,
  'downgrade',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionRefreshFailed = LogEvent(
  LogSubsystem.subscription,
  'refresh',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionLegacyTrialDegraded = LogEvent(
  LogSubsystem.subscription,
  'legacy_trial',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionSyncTrace = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionSyncBlocked = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionSyncDegraded = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionSyncFailed = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionCacheMutationTrace = LogEvent(
  LogSubsystem.subscription,
  'cache_mutation',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionCacheMutationBlocked = LogEvent(
  LogSubsystem.subscription,
  'cache_mutation',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionCacheMutationFailed = LogEvent(
  LogSubsystem.subscription,
  'cache_mutation',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionCacheStaleTrace = LogEvent(
  LogSubsystem.subscription,
  'cache_stale',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionServerRefreshTrace = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionServerRefreshOk = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionServerRefreshStarted = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionServerRefreshTimedOut = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionServerRefreshDegraded = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionServerRefreshCancelled = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionServerRefreshFailed = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionWriteDrainTimedOut = LogEvent(
  LogSubsystem.subscription,
  'write_drain',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionRealtimeTrace = LogEvent(
  LogSubsystem.subscription,
  'realtime',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionRealtimeBlocked = LogEvent(
  LogSubsystem.subscription,
  'realtime',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionRealtimeDegraded = LogEvent(
  LogSubsystem.subscription,
  'realtime',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionRealtimeOk = LogEvent(
  LogSubsystem.subscription,
  'realtime',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionRealtimeFailed = LogEvent(
  LogSubsystem.subscription,
  'realtime',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionTrialStatusFailed = LogEvent(
  LogSubsystem.subscription,
  'trial_status',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionNudgeTrace = LogEvent(
  LogSubsystem.subscription,
  'nudge',
  LogOutcome.trace,
  category: LogCategory.general,
);
const subscriptionStatusSyncOk = LogEvent(
  LogSubsystem.subscription,
  'status_sync',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionStatusSyncFailed = LogEvent(
  LogSubsystem.subscription,
  'status_sync',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionDowngradeAuditFailed = LogEvent(
  LogSubsystem.subscription,
  'downgrade_audit',
  LogOutcome.failed,
  category: LogCategory.general,
);

/// The trusted entitlement-clock high-water mark could not be persisted.
const subscriptionEntitlementClockPersistDegraded = LogEvent(
  LogSubsystem.subscription,
  'entitlement_clock_persist',
  LogOutcome.degraded,
  category: LogCategory.general,
);

const subscriptionDevicesLoadFailed = LogEvent(
  LogSubsystem.subscription,
  'devices_load',
  LogOutcome.failed,
  category: LogCategory.general,
);

const subscriptionEntitlementReadDegraded = LogEvent(
  LogSubsystem.subscription,
  'entitlement_read',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionEntitlementReadTimedOut = LogEvent(
  LogSubsystem.subscription,
  'entitlement_read',
  LogOutcome.timedOut,
  category: LogCategory.general,
);

/// Every event declared in this library, in declaration order.
const subscriptionAccountGateObserved = LogEvent(
  LogSubsystem.subscription,
  'account_gate',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionAccountGateFailed = LogEvent(
  LogSubsystem.subscription,
  'account_gate',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionCheckoutIdentityStarted = LogEvent(
  LogSubsystem.subscription,
  'checkout_identity',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionCheckoutIdentityOk = LogEvent(
  LogSubsystem.subscription,
  'checkout_identity',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionCheckoutIdentityTimedOut = LogEvent(
  LogSubsystem.subscription,
  'checkout_identity',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionCheckoutIdentityFailed = LogEvent(
  LogSubsystem.subscription,
  'checkout_identity',
  LogOutcome.failed,
  category: LogCategory.general,
);
const subscriptionSignedOutRestoreObserved = LogEvent(
  LogSubsystem.subscription,
  'signed_out_restore',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionSyncCancelled = LogEvent(
  LogSubsystem.subscription,
  'sync',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionCacheMutationCancelled = LogEvent(
  LogSubsystem.subscription,
  'cache_mutation',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionServerRefreshObserved = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionServerRefreshBlocked = LogEvent(
  LogSubsystem.subscription,
  'server_refresh',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionDeviceRegistrationBlocked = LogEvent(
  LogSubsystem.subscription,
  'device_registration',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionDeviceRegistrationObserved = LogEvent(
  LogSubsystem.subscription,
  'device_registration',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionDeviceSessionProbeBlocked = LogEvent(
  LogSubsystem.subscription,
  'device_session_probe',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionDeviceSessionProbeObserved = LogEvent(
  LogSubsystem.subscription,
  'device_session_probe',
  LogOutcome.observed,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadStarted = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.started,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadOk = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.ok,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadTimedOut = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadDegraded = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadBlocked = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionOfferingsLoadCancelled = LogEvent(
  LogSubsystem.subscription,
  'offerings_load',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionRestoreBlocked = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const subscriptionRestoreCancelled = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.cancelled,
  category: LogCategory.general,
);
const subscriptionRestoreDegraded = LogEvent(
  LogSubsystem.subscription,
  'restore_purchases',
  LogOutcome.degraded,
  category: LogCategory.general,
);

const subscriptionEvents = <LogEvent>[
  subscriptionSyncCancelled,
  subscriptionCacheMutationCancelled,
  subscriptionServerRefreshObserved,
  subscriptionServerRefreshBlocked,
  subscriptionDeviceRegistrationBlocked,
  subscriptionDeviceRegistrationObserved,
  subscriptionDeviceSessionProbeBlocked,
  subscriptionDeviceSessionProbeObserved,
  subscriptionOfferingsLoadStarted,
  subscriptionOfferingsLoadOk,
  subscriptionOfferingsLoadTimedOut,
  subscriptionOfferingsLoadDegraded,
  subscriptionOfferingsLoadBlocked,
  subscriptionOfferingsLoadCancelled,
  subscriptionRestoreBlocked,
  subscriptionRestoreCancelled,
  subscriptionRestoreDegraded,

  subscriptionAccountGateObserved,
  subscriptionAccountGateFailed,
  subscriptionCheckoutIdentityStarted,
  subscriptionCheckoutIdentityOk,
  subscriptionCheckoutIdentityTimedOut,
  subscriptionCheckoutIdentityFailed,
  subscriptionSignedOutRestoreObserved,

  subscriptionSyncStarted,
  subscriptionSyncOk,
  subscriptionSyncTimedOut,
  subscriptionCustomerInfoRefreshStarted,
  subscriptionCustomerInfoRefreshOk,
  subscriptionCustomerInfoRefreshDegraded,
  subscriptionCustomerInfoRefreshTimedOut,
  subscriptionCustomerInfoRefreshCancelled,
  subscriptionCustomerInfoRefreshBlocked,

  subscriptionEntitlementReadDegraded,
  subscriptionEntitlementReadTimedOut,
  subscriptionRestoreFailed,
  subscriptionRestoreTimedOut,
  subscriptionManagementUnavailable,
  subscriptionDeviceRegistrationCheckTimedOut,
  subscriptionDeviceRegistrationTimedOut,
  subscriptionDeviceListTimedOut,
  subscriptionDeviceDeactivationTimedOut,
  subscriptionDeviceDeactivationFailed,
  subscriptionDeviceTouchTimedOut,
  subscriptionCloudAccountObserved,
  subscriptionLinkTimedOut,
  subscriptionLinkFailed,
  subscriptionPurchaseGateFailed,
  subscriptionTrialStartFailed,
  subscriptionPurchaseFailed,
  subscriptionDesktopSignInFailed,
  subscriptionDesktopCheckoutFailed,
  subscriptionDesktopCheckoutBlocked,
  subscriptionDesktopPurchasePollTimedOut,
  subscriptionDesktopPurchasePollFailed,
  subscriptionStoreOpenFailed,
  subscriptionStatusLoadFailed,
  subscriptionSyncResponseDegraded,
  subscriptionIdentityLookupDegraded,
  subscriptionLinkOk,
  subscriptionTipProductsLoadFailed,
  subscriptionTipPurchaseFailed,
  subscriptionTipProductsLoadBlocked,
  subscriptionTipProductsLoadOk,
  subscriptionTipProductsLoadDegraded,
  subscriptionTipPurchaseBlocked,
  subscriptionTipPurchaseStarted,
  subscriptionTipPurchaseOk,
  subscriptionTipPurchaseObserved,
  subscriptionAccountDeletionStatusDegraded,
  subscriptionDesktopCheckoutStarted,
  subscriptionDesktopEntitlementTrace,
  subscriptionDesktopEntitlementOk,
  subscriptionDesktopEntitlementFailed,
  subscriptionDesktopPurchasePollStarted,
  subscriptionDesktopPurchasePollOk,
  subscriptionManagementUrlFailed,
  subscriptionDeviceRegistrationOk,
  subscriptionDeviceListFailed,
  subscriptionDeviceDeactivationOk,
  subscriptionDeviceTouchTrace,
  subscriptionDeviceNameTrace,
  subscriptionDeviceSessionProbeDegraded,
  subscriptionDeviceSessionAvailabilityObserved,
  subscriptionDowngradeTrace,
  subscriptionDowngradeStarted,
  subscriptionDowngradeOk,
  subscriptionDowngradeActionOk,
  subscriptionDowngradeActionFailed,
  subscriptionRevenueCatInitializeTrace,
  subscriptionRevenueCatInitializeBlocked,
  subscriptionRevenueCatInitializeOk,
  subscriptionRevenueCatInitializeFailed,
  subscriptionRevenueCatOperationTrace,
  subscriptionIdentityReconcileTrace,
  subscriptionIdentityReconcileFailed,
  subscriptionLinkBlocked,
  subscriptionLinkStarted,
  subscriptionLinkTrace,
  subscriptionUnlinkStarted,
  subscriptionUnlinkOk,
  subscriptionUnlinkFailed,
  subscriptionAnonymousIdentityFailed,
  subscriptionStatusUpdateTrace,
  subscriptionCustomerInfoRefreshFailed,
  subscriptionOfferingsLoadFailed,
  subscriptionPurchaseStarted,
  subscriptionPurchaseOk,
  subscriptionPurchaseCancelled,
  subscriptionRestoreStarted,
  subscriptionRestoreOk,
  subscriptionRestoreObserved,
  subscriptionAuthTransitionFailed,
  subscriptionSourceDegraded,
  subscriptionDeviceRegistrationDegraded,
  subscriptionAuthWorkDegraded,
  subscriptionStatusDegraded,
  subscriptionSyncAccessObserved,
  subscriptionDowngradeObserved,
  subscriptionRefreshFailed,
  subscriptionLegacyTrialDegraded,
  subscriptionSyncTrace,
  subscriptionSyncBlocked,
  subscriptionSyncDegraded,
  subscriptionSyncFailed,
  subscriptionCacheMutationTrace,
  subscriptionCacheMutationBlocked,
  subscriptionCacheMutationFailed,
  subscriptionCacheStaleTrace,
  subscriptionServerRefreshTrace,
  subscriptionServerRefreshOk,
  subscriptionServerRefreshStarted,
  subscriptionServerRefreshTimedOut,
  subscriptionServerRefreshDegraded,
  subscriptionServerRefreshCancelled,
  subscriptionServerRefreshFailed,
  subscriptionWriteDrainTimedOut,
  subscriptionRealtimeTrace,
  subscriptionRealtimeBlocked,
  subscriptionRealtimeDegraded,
  subscriptionRealtimeOk,
  subscriptionRealtimeFailed,
  subscriptionTrialStatusFailed,
  subscriptionNudgeTrace,
  subscriptionStatusSyncOk,
  subscriptionStatusSyncFailed,
  subscriptionDowngradeAuditFailed,
  subscriptionEntitlementClockPersistDegraded,
  subscriptionDevicesLoadFailed,
];

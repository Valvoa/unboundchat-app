// SPDX-License-Identifier: MIT
import 'package:platform_api/platform_api.dart';

import 'src/diagnostics.dart';
import 'src/apple_sign_in.dart';
import 'src/billing.dart';
import 'src/store_auth_push.dart';

export 'package:platform_api/platform_api.dart';

/// Distribution selected by the dependency graph, never a runtime flag.
const platformDistribution = 'play';

/// Uses the host's consent-owned Sentry session; construction makes no calls.
final DiagnosticsSessionPort platformDiagnostics = PlayDiagnostics();

/// Thin store adapter; initialize it for the current account before use.
final PurchasesPort platformPurchases = PlayPurchases();

/// Reads store rights, never local capability or hosted spending authority.
final EntitlementPort platformEntitlements = platformPurchases as PlayPurchases;

/// Store-owned Android update flows.
final UpdatePort platformUpdates = PlayUpdates();

/// Native Google adapter; construction does not initialize the SDK.
final GoogleAuthPort platformGoogleAuth = PlayGoogleAuth();

/// Native Apple credentials; nonce and account ownership remain in the app.
final AppleSignInPort platformAppleSignIn = PlayAppleSignIn();

/// Reuses the native installation-ID channel, not a Firebase Dart SDK.
final PushPort platformPush = PlayPush();

/// Anonymous-first billing used by the existing host identity reconciler.
final BillingPort platformBilling = PlayBilling();

// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/config/supabase_providers.dart';
import '../../features/settings/presentation/widgets/sync_auth_dialog.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/storage/secure_storage_service.dart';
import '../../services/subscription/premium_features.dart';

enum PendingIdentityActionKind {
  startTrial,
  purchase,
  desktopPurchase,
  restorePurchases,
  linkSubscription,
  enableSync,
}

final class PendingIdentityAction {
  PendingIdentityAction({
    required this.kind,
    required this.requestedFromIdentity,
    required this.requestedAt,
    this.feature,
    this.packageIdentifier,
    this.anonymousAccountEmail,
    this.anonymousAccountSetupOnly = false,
    this.accountGate = false,
    this.accountGateFromUpgrade = false,
    this.allowPurchaseAccountSwitch = false,
    this.anonymousAccountRecovery = false,
  }) : _inFlightApiKey = _PendingIdentityApiKey(),
       _replaced = null,
       _recoveryCredentials = _PendingRecoveryCredentials();

  PendingIdentityAction._({
    required this.kind,
    required this.requestedFromIdentity,
    required this.requestedAt,
    required this.feature,
    required this.packageIdentifier,
    required this.anonymousAccountEmail,
    required this.anonymousAccountSetupOnly,
    required this.accountGate,
    required this.accountGateFromUpgrade,
    required this.allowPurchaseAccountSwitch,
    required this.anonymousAccountRecovery,
    required _PendingIdentityApiKey inFlightApiKey,
    required PendingIdentityAction? replaced,
  }) : _inFlightApiKey = inFlightApiKey,
       _replaced = replaced,
       _recoveryCredentials = _PendingRecoveryCredentials();

  final PendingIdentityActionKind kind;
  final LocalDataIdentity requestedFromIdentity;
  final DateTime requestedAt;
  final PremiumFeature? feature;
  final String? packageIdentifier;
  final String? anonymousAccountEmail;
  final bool anonymousAccountSetupOnly;
  final bool accountGate;
  final bool accountGateFromUpgrade;
  final bool allowPurchaseAccountSwitch;
  final _PendingIdentityApiKey _inFlightApiKey;

  /// The account was recovered from its words; its derived key is installed
  /// after the partition switch instead of the new-account setup.
  final bool anonymousAccountRecovery;
  final _PendingRecoveryCredentials _recoveryCredentials;

  /// The action this recovery copy stands in for while its sign-in runs.
  final PendingIdentityAction? _replaced;
  bool _continuationCancelled = false;

  /// The person backed out of the original action; only the key is wanted.
  bool get continuationCancelled => _continuationCancelled;

  bool _isRecoveryCopyOf(PendingIdentityAction action) =>
      anonymousAccountRecovery && identical(_replaced, action);

  /// Billing establishes the entitlement needed to create a sync profile.
  /// Its staged encryption setup is completed when Cloud Sync is opened.
  bool get requiresAnonymousSyncSetup =>
      kind == PendingIdentityActionKind.enableSync;

  bool get hasInFlightApiKey => _inFlightApiKey.hasValue;

  ApiProvider? get inFlightApiKeyProvider => _inFlightApiKey.provider;

  bool get hasRecoveryCredentials => _recoveryCredentials.hasValue;

  bool isForAnonymousAccount(String? email) =>
      email != null &&
      anonymousAccountEmail?.trim().toLowerCase() == email.trim().toLowerCase();

  /// Whether [identity] must settle its Guest workspace choice before this
  /// action is taken. Reading the cloud earlier could fill an empty account.
  bool waitsForGuestChoice(LocalDataIdentity identity) =>
      anonymousAccountRecovery &&
      identity.isAuthenticated &&
      identity != requestedFromIdentity;

  PendingIdentityAction withAnonymousAccountEmail(
    String email, {
    bool anonymousAccountRecovery = false,
  }) {
    return PendingIdentityAction._(
      kind: kind,
      requestedFromIdentity: requestedFromIdentity,
      requestedAt: requestedAt,
      feature: feature,
      packageIdentifier: packageIdentifier,
      anonymousAccountEmail: email,
      anonymousAccountSetupOnly: anonymousAccountSetupOnly,
      accountGate: accountGate,
      accountGateFromUpgrade: accountGateFromUpgrade,
      allowPurchaseAccountSwitch: allowPurchaseAccountSwitch,
      anonymousAccountRecovery: anonymousAccountRecovery,
      inFlightApiKey: _inFlightApiKey,
      replaced: anonymousAccountRecovery ? this : null,
    );
  }

  void _stageInFlightApiKey(ApiProvider provider, String key) {
    _inFlightApiKey.stage(provider, key);
  }

  void clearInFlightApiKey() {
    _inFlightApiKey.clear();
  }

  Future<void> applyInFlightApiKey(
    Future<void> Function(ApiProvider provider, String key) save,
  ) {
    return _inFlightApiKey.apply(save);
  }

  void clearRecoveryCredentials() {
    _recoveryCredentials.clear();
  }

  /// Calls [onEnded] once, when the credentials are used up or cleared.
  void whenRecoveryEnds(void Function() onEnded) {
    _recoveryCredentials.onEnded = onEnded;
  }

  /// Runs [install] at most once, then forgets the credentials in any case.
  Future<void> applyRecoveryCredentials(
    Future<void> Function(String password, Uint8List salt) install,
  ) {
    return _recoveryCredentials.apply(install);
  }
}

/// Memory-only recovery secret for the current sign-in. Never persisted,
/// logged or carried in an error.
final class _PendingRecoveryCredentials {
  String? _password;
  Uint8List? _salt;
  void Function()? onEnded;

  bool get hasValue => _password != null;

  void stage(String password, Uint8List salt) {
    _password = password;
    _salt = Uint8List.fromList(salt);
  }

  void clear() {
    _password = null;
    _salt = null;
    final ended = onEnded;
    onEnded = null;
    ended?.call();
  }

  Future<void> apply(
    Future<void> Function(String password, Uint8List salt) install,
  ) async {
    final password = _password;
    final salt = _salt;
    _password = null;
    try {
      if (password != null && salt != null) await install(password, salt);
    } finally {
      clear();
    }
  }
}

final class _PendingIdentityApiKey {
  ApiProvider? _provider;
  String? _key;

  bool get hasValue => _key != null;

  ApiProvider? get provider => _provider;

  void stage(ApiProvider provider, String key) {
    _provider = provider;
    _key = key;
  }

  void clear() {
    _provider = null;
    _key = null;
  }

  Future<void> apply(
    Future<void> Function(ApiProvider provider, String key) save,
  ) async {
    final provider = _provider;
    final key = _key;
    if (provider == null || key == null) return;

    try {
      await save(provider, key);
    } finally {
      clear();
    }
  }
}

/// Settled Guest workspace choice of one identity; `failed` means detection
/// ended in an error without a usable result.
typedef GuestChoiceOutcome = ({LocalDataIdentity identity, bool failed});

/// Lets the Guest workspace offer tell the resumer above it, within the same
/// shell and frame, that the choice is settled. Null while it is open.
class GuestChoiceScope extends InheritedWidget {
  const GuestChoiceScope({
    super.key,
    required this.outcome,
    required super.child,
  });

  final ValueNotifier<GuestChoiceOutcome?> outcome;

  static void report(BuildContext context, GuestChoiceOutcome? outcome) =>
      context.getInheritedWidgetOfExactType<GuestChoiceScope>()?.outcome.value =
          outcome;

  @override
  bool updateShouldNotify(GuestChoiceScope oldWidget) => false;
}

final pendingIdentityActionProvider =
    NotifierProvider<PendingIdentityActionNotifier, PendingIdentityAction?>(
      PendingIdentityActionNotifier.new,
    );

class PendingIdentityActionNotifier extends Notifier<PendingIdentityAction?> {
  static const expiry = Duration(minutes: 15);
  LocalDataIdentity? _recoveryAccount;

  @override
  PendingIdentityAction? build() {
    // A Guest recovery may cross into its account, never out of it.
    PendingIdentityAction? pending;
    listenSelf((_, next) {
      pending = next;
      _recoveryAccount = null;
    });
    ref.onDispose(() => pending?.clearRecoveryCredentials());
    ref.listen(localDataIdentityProvider, (_, current) {
      final action = state;
      if (_recoveryAccount != null &&
          current != _recoveryAccount &&
          action != null) {
        clear(action);
      }
    });
    return null;
  }

  /// Whether the container still accepts writes after an await.
  bool get isMounted => ref.mounted;

  void record(PendingIdentityAction action) {
    final superseded = state;
    if (identical(superseded, action)) return;
    if (superseded != null) {
      superseded.clearInFlightApiKey();
      superseded.clearRecoveryCredentials();
      _logDropped(superseded, AppErrorCode.pendingIdentityActionSuperseded);
    }
    state = action;
    AppLogger.instance.event(
      LogEvents.uiPendingIdentityActionRecorded,
      fields: {'operation': LogValue.name(action.kind)},
    );
  }

  void clear(PendingIdentityAction action) {
    final current = state;
    if (current != null && current._isRecoveryCopyOf(action)) {
      // The recovery sign-in still runs and still wants its key.
      current._continuationCancelled = true;
      current.clearInFlightApiKey();
      return;
    }
    if (!identical(current, action)) return;
    action.clearInFlightApiKey();
    action.clearRecoveryCredentials();
    state = null;
  }

  bool stageInFlightApiKey({
    required PendingIdentityAction expected,
    required ApiProvider provider,
    required String key,
  }) {
    if (!identical(state, expected)) return false;
    // Without a Guest action to go on with, a key saved as Guest stays there.
    if (expected.anonymousAccountRecovery &&
        (expected.anonymousAccountSetupOnly ||
            expected.continuationCancelled)) {
      return false;
    }
    expected._stageInFlightApiKey(provider, key);
    return true;
  }

  /// Stages the recovery password and salt in memory only, for [expected].
  bool stageRecoveryCredentials({
    required PendingIdentityAction expected,
    required String password,
    required Uint8List salt,
  }) {
    if (!identical(state, expected)) return false;
    expected._recoveryCredentials.stage(password, salt);
    return true;
  }

  /// Hands a Guest's recovery to the resumer before its sign-in starts, on top
  /// of the pending Guest action if that can still continue. Returns null when an
  /// earlier try for the same account still holds its key: that try goes on, and
  /// this one has nothing to undo.
  PendingIdentityAction? stageRecoveryHandoff({
    required String email,
    required String password,
    required Uint8List salt,
    required DateTime now,
  }) {
    final pending = state;
    if (pending != null &&
        pending.anonymousAccountRecovery &&
        pending.hasRecoveryCredentials &&
        pending.isForAnonymousAccount(email) &&
        now.difference(pending.requestedAt) <= expiry) {
      return null;
    }
    // Other words stand in for the same original as the first ones.
    final original = switch (pending) {
      PendingIdentityAction(anonymousAccountRecovery: true) =>
        pending.continuationCancelled ? null : pending._replaced,
      _ => pending,
    };
    final PendingIdentityAction staged;
    if (pending == null ||
        original == null ||
        !original.requestedFromIdentity.isGuest ||
        now.difference(original.requestedAt) > expiry) {
      staged = PendingIdentityAction(
        kind: PendingIdentityActionKind.enableSync,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: now,
        anonymousAccountEmail: email,
        anonymousAccountSetupOnly: true,
        anonymousAccountRecovery: true,
      );
      record(staged);
    } else {
      staged = original.withAnonymousAccountEmail(
        email,
        anonymousAccountRecovery: true,
      );
      pending.clearRecoveryCredentials();
      replace(pending, staged);
    }
    stageRecoveryCredentials(expected: staged, password: password, salt: salt);
    return staged;
  }

  /// Authentication succeeded but opening this account stopped at the
  /// missing-key card. The normal resumer still owns this sign-in.
  bool retainForStartFresh(PendingIdentityAction staged, String? errorCode) {
    if (errorCode != AppErrorCode.syncAuthPartitionUnavailable ||
        !ref.mounted ||
        !identical(state, staged) ||
        !ref.exists(localDataPartitionControllerProvider)) {
      return false;
    }
    final failure = ref.read(localDataPartitionControllerProvider);
    final user = ref.read(supabaseClientProvider).auth.currentUser;
    if (!failure.canStartFresh ||
        user == null ||
        !staged.isForAnonymousAccount(user.email) ||
        failure.activeIdentity.userId != user.id ||
        failure.activeIdentity != ref.read(localDataIdentityProvider)) {
      return false;
    }
    _recoveryAccount = failure.activeIdentity;
    return true;
  }

  /// Takes [staged] back after its sign-in failed. Once it was claimed or
  /// superseded this does nothing: a running install still needs its hold.
  void undoRecoveryHandoff(PendingIdentityAction staged) {
    if (!identical(state, staged)) return;
    staged.clearRecoveryCredentials();
    state = staged.continuationCancelled ? null : staged._replaced;
  }

  /// Whether a recovery took over from the action that opened the sign-in, also
  /// one that only sets up because that action had expired.
  bool get _recoveryOwnsSignIn => state?.anonymousAccountRecovery ?? false;

  void replace(
    PendingIdentityAction expected,
    PendingIdentityAction replacement,
  ) {
    if (!identical(state, expected)) {
      throw StateError('Pending identity action changed before replacement');
    }
    state = replacement;
  }

  void restore(
    PendingIdentityAction replacement,
    PendingIdentityAction original,
  ) {
    if (identical(state, replacement)) state = original;
  }

  void reportDropped(PendingIdentityAction action, String errorCode) {
    _logDropped(action, errorCode);
  }

  PendingIdentityAction? takeForResume({
    required PendingIdentityAction action,
    required LocalDataIdentity currentIdentity,
    required String? authenticatedUserId,
    required DateTime now,
  }) {
    if (!identical(state, action)) return null;

    if (now.difference(action.requestedAt) > expiry) {
      action.clearInFlightApiKey();
      action.clearRecoveryCredentials();
      state = null;
      _logDropped(action, AppErrorCode.pendingIdentityActionExpired);
      return null;
    }

    final identityMatches =
        currentIdentity.isAuthenticated &&
        authenticatedUserId != null &&
        currentIdentity.userId == authenticatedUserId &&
        (action.requestedFromIdentity.isGuest ||
            action.requestedFromIdentity == currentIdentity ||
            // Only the explicit purchase-ownership recovery route may switch
            // accounts, and it must never transport a previous account's key.
            (action.allowPurchaseAccountSwitch &&
                action.accountGate &&
                action.kind == PendingIdentityActionKind.linkSubscription &&
                !action.hasInFlightApiKey));
    if (!identityMatches) {
      action.clearInFlightApiKey();
      action.clearRecoveryCredentials();
      state = null;
      _logDropped(action, AppErrorCode.pendingIdentityActionIdentityMismatch);
      return null;
    }

    // Clear before dispatch so rebuilds and duplicate ready observations cannot
    // fire the same action twice.
    state = null;
    AppLogger.instance.event(
      LogEvents.uiPendingIdentityActionResumed,
      fields: {'operation': LogValue.name(action.kind)},
    );
    return action;
  }

  void _logDropped(PendingIdentityAction action, String errorCode) {
    AppLogger.instance.event(
      LogEvents.uiPendingIdentityActionDropped,
      fields: {
        'operation': LogValue.name(action.kind),
        'errorCode': LogValue.errorCode(errorCode),
      },
    );
  }
}

/// A short-lived hand-off from the root resumer to the rebuilt destination.
///
/// This is separate from [pendingIdentityActionProvider]: the pending action is
/// already cleared before dispatch for idempotency. It also stores plain,
/// process-local data and has no account-scoped dependencies.
final resumingIdentityActionProvider =
    NotifierProvider<ResumingIdentityActionNotifier, PendingIdentityAction?>(
      ResumingIdentityActionNotifier.new,
    );

class ResumingIdentityActionNotifier extends Notifier<PendingIdentityAction?> {
  @override
  PendingIdentityAction? build() => null;

  void stage(PendingIdentityAction action) => state = action;

  /// Takes the staged action of [kind], requiring the same object if [expected]
  /// is provided.
  PendingIdentityAction? take(
    PendingIdentityActionKind kind, {
    PendingIdentityAction? expected,
  }) {
    final action = state;
    if (action == null || action.kind != kind) return null;
    if (expected != null && !identical(action, expected)) return null;
    state = null;
    return action;
  }

  void clear(PendingIdentityAction action) {
    if (identical(state, action)) state = null;
  }
}

typedef IdentityDialogLauncher = Future<bool?> Function(BuildContext context);

final identityDialogLauncherProvider = Provider<IdentityDialogLauncher>(
  (_) => SyncAuthDialog.show,
);

/// Records an identity-dependent action before entering the disposable auth
/// route, then preserves the existing inline continuation when that route
/// returns normally.
Future<bool> signInThenContinue({
  required BuildContext context,
  required WidgetRef ref,
  required PendingIdentityAction action,
  required IdentityDialogLauncher showAuthDialog,
  required FutureOr<void> Function() continueAction,
}) async {
  final notifier = ref.read(pendingIdentityActionProvider.notifier);
  notifier.record(action);
  try {
    final success = await showAuthDialog(context);
    // The resumer installs the recovered key first, then continues.
    if (success == true && notifier._recoveryOwnsSignIn) return false;
    if (action.accountGate && success == true) {
      // A partition switch can dispose the caller. The root resumer then
      // owns this action; an old route must not clear or dispatch it again.
      if (!context.mounted) return false;
      final claimed = notifier.takeForResume(
        action: action,
        currentIdentity: ref.read(localDataIdentityProvider),
        authenticatedUserId: ref.read(currentUserProvider)?.id,
        now: DateTime.now(),
      );
      if (claimed == null) return false;
      await continueAction();
      return true;
    }
    notifier.clear(action);
    if (success != true) return false;
    await continueAction();
    return true;
  } catch (error) {
    notifier.clear(action);
    rethrow;
  }
}

// SPDX-License-Identifier: MIT
part of 'settings_sync_controller.dart';

/// The local signup record. Missing choices default to sync off.
final class _AnonymousSetup {
  _AnonymousSetup(this.email, this.password, this.salt, this.syncChosen);

  final String email;
  final String password;
  final Uint8List salt;
  final bool syncChosen;

  factory _AnonymousSetup.parse(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic> || decoded['version'] != 1) {
      throw const FormatException('invalid pending anonymous setup');
    }
    final email = (decoded['email'] as String).trim().toLowerCase();
    final password = decoded['password'] as String;
    final salt = base64Decode(decoded['salt'] as String);
    if (!valid(email, password, salt)) {
      throw const FormatException('invalid pending anonymous setup');
    }
    return _AnonymousSetup(
      email,
      password,
      salt,
      decoded['syncChosen'] == true,
    );
  }

  static bool valid(String email, String password, Uint8List salt) =>
      AnonCredentialService.isAnonymousEmail(email) &&
      password.isNotEmpty &&
      (salt.length == 16 || salt.length == 32);

  bool matches(SyncAuthService auth) =>
      auth.isAnonymousAccount && auth.userEmail?.trim().toLowerCase() == email;
}

/// Only the setup resume boundary has already reported this failure.
bool hasReportedAnonymousSetupFailure(Object error) =>
    error is FailureDiagnostic && error.reason == 'anonymous_setup_resume';

/// A staged word-derived key must not be replaced by a new passphrase.
/// This read is local even when the Guest decision prevents setup from running.
final hasPendingAnonymousSetupProvider = FutureProvider.autoDispose<bool>((
  ref,
) async {
  final auth = ref.watch(syncAuthProvider);
  ref.watch(syncUserEmailProvider);
  final storage = ref.watch(secureStorageProvider);
  try {
    final raw = await storage.readPendingAnonymousAccountSetup();
    return raw != null && _AnonymousSetup.parse(raw).matches(auth);
  } catch (error) {
    // The record may contain credentials. Do not log its contents.
    AppLogger.instance.event(
      LogEvents.settingsPendingAnonymousSetupFailed,
      fields: {
        'state': LogValue.token('inspect_failed'),
        'errorRuntimeType': LogValue.errorType(error),
      },
    );
    rethrow;
  }
}, retry: (_, _) => null);

/// Repeat the failed local checks without starting a transfer.
void retryAnonymousSetupInspection(
  ProviderContainer container, {
  required bool retryGuestCheck,
}) {
  container.invalidate(hasPendingAnonymousSetupProvider);
  if (retryGuestCheck) {
    container.invalidate(settings.legacyGuestWorkspaceDetectionProvider);
  }
}

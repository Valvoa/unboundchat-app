// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/local_data/local_data_identity.dart';

/// Device-local disclosure acknowledgement, isolated with the active identity.
final hermesSimpleModeNoticeStoreProvider =
    Provider<HermesSimpleModeNoticeStore>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      return HermesSimpleModeNoticeStore(
        ref.watch(localDataPreferencesProvider(identity)),
      );
    });

/// Reports the failed preference stage without depending on a logging service.
class HermesSimpleModePreferenceFailure implements Exception {
  const HermesSimpleModePreferenceFailure(this.cause, this.action);

  final Object cause;
  final String action;
}

/// Claims synchronously after loading so two mounted chats cannot both show it.
class HermesSimpleModeNoticeStore {
  HermesSimpleModeNoticeStore(this._preferences);

  static const storageKey = 'hermes_simple_mode_notice_shown_v1';
  final Future<LocalDataPreferences> _preferences;
  bool _claimed = false;

  Future<bool> claimNotice({
    required bool Function() isCurrent,
    void Function()? onClaimed,
  }) async {
    if (_claimed) return false;
    final LocalDataPreferences preferences;
    try {
      preferences = await _preferences;
      if (!isCurrent() || _claimed) return false;
      if (preferences.getBool(storageKey) == true) {
        _claimed = true;
        return false;
      }
    } catch (error) {
      throw HermesSimpleModePreferenceFailure(error, 'read');
    }
    // Keep the ownership check and presentation in one synchronous turn.
    _claimed = true;
    onClaimed?.call();
    try {
      if (!await preferences.setBool(storageKey, true)) {
        throw StateError('Simple mode notice acknowledgement refused');
      }
    } catch (error) {
      throw HermesSimpleModePreferenceFailure(error, 'write');
    }
    return true;
  }
}

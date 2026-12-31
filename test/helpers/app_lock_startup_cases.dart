// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

/// Device state at the lock boundary. Portable restore never supplies lock
/// fields, and setting aside a database does not reset device preferences.
typedef LockStartupCase = ({
  String name,
  Map<String, Object> preferences,
  bool verifier,
  LocalDataIdentity identity,
  AppLockMode expected,
});

Iterable<LockStartupCase> lockStartupCases() sync* {
  LockStartupCase device(
    String name, {
    Map<String, Object> preferences = const {},
    bool verifier = true,
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
    AppLockMode expected = AppLockMode.pin,
  }) => (
    name: name,
    preferences: preferences,
    verifier: verifier,
    identity: identity,
    expected: expected,
  );

  yield device(
    'first installation',
    verifier: false,
    expected: AppLockMode.disabled,
  );
  yield device(
    'new device after portable restore',
    preferences: {'theme_mode': 1},
    verifier: false,
    expected: AppLockMode.disabled,
  );
  yield device('restore with destination PIN', preferences: {'theme_mode': 1});
  yield device(
    'account change',
    identity: LocalDataIdentity.authenticated('second'),
  );
  yield device('sign-out to guest with device PIN');
  yield device(
    'start fresh with device mode intact',
    preferences: {'app_lock_mode': AppLockMode.pin.index},
  );
  yield device(
    'start fresh without a device lock',
    preferences: {'app_locale': 'en'},
    verifier: false,
    expected: AppLockMode.disabled,
  );
  yield device(
    'saved off with pending cleanup',
    preferences: {'app_lock_mode': AppLockMode.disabled.index},
    expected: AppLockMode.disabled,
  );
  yield device(
    'saved biometric choice',
    preferences: {'app_lock_mode': AppLockMode.biometric.index},
    expected: AppLockMode.biometric,
  );
  for (final verifier in [false, true]) {
    yield device(
      'above-range mode (PIN $verifier)',
      preferences: {'app_lock_mode': AppLockMode.values.length},
      verifier: verifier,
      expected: AppLockMode.biometric,
    );
  }
  for (final value in <Object>[-1, 0.0, 1.0, '0', false]) {
    yield device(
      'mode decoding ($value)',
      preferences: {'app_lock_mode': value},
    );
  }
}

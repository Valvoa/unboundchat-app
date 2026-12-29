// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/settings/data/providers/password_recovery_provider.dart';

/// Controlled work at the presentation adapter boundary, never a fake SDK.
final class RecoveryFormFixture implements PasswordRecoveryFormAuthority {
  bool current = true;
  int submissions = 0;
  int dismissals = 0;
  int closures = 0;
  Future<PasswordRecoveryResult>? submitResult;
  Future<bool>? dismissalResult;
  Future<PasswordRecoveryResult>? _admitted;
  Future<bool>? _dismissal;

  @override
  bool get isCurrent => current;

  @override
  Future<PasswordRecoveryResult> submit(String password) {
    if (!current || _admitted != null) {
      return Future.value(PasswordRecoveryResult.unavailable);
    }
    submissions++;
    final work = submitResult ?? Future.value(PasswordRecoveryResult.success);
    _admitted = work;
    return work.whenComplete(() {
      if (identical(_admitted, work)) _admitted = null;
    });
  }

  @override
  Future<bool> dismiss() {
    dismissals++;
    final work = dismissalResult ?? Future.value(true);
    _dismissal = work;
    return work
        .then((dismissed) {
          if (dismissed) current = false;
          return dismissed;
        })
        .whenComplete(() {
          if (identical(_dismissal, work)) _dismissal = null;
        });
  }

  @override
  Future<void> close() async {
    closures++;
    current = false;
    await _admitted;
    await _dismissal;
  }
}

class RecoveryFixtureOwner extends Notifier<PasswordRecoveryFormAuthority?> {
  @override
  PasswordRecoveryFormAuthority? build() => null;
  void replace(PasswordRecoveryFormAuthority? owner) => state = owner;
}

final recoveryFixtureOwnerProvider =
    NotifierProvider<RecoveryFixtureOwner, PasswordRecoveryFormAuthority?>(
      RecoveryFixtureOwner.new,
    );

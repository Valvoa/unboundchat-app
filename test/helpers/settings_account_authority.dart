// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_auth_service.dart';

class TestAccountAuthority implements SyncAccountOperationAuthority {
  bool current = true;
  bool closed = false;
  @override
  bool isCurrent() => current;
  @override
  void requireCurrent() {
    if (!current) throw StateError('stale');
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

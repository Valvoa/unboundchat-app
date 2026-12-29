// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/local_data/local_data_identity.dart';

class MemoryIdentityPersistence implements LocalDataIdentityPersistence {
  LocalDataIdentity value = LocalDataIdentity.authenticated('owner');
  @override
  Future<LocalDataIdentity> read() async => value;
  @override
  Future<void> write(LocalDataIdentity identity) async => value = identity;
}

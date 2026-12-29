// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'single group root survives recreation without expanding alias IDs',
    () async {
      final storage = SecureStorageService();
      final record = jsonEncode({
        'version': 1,
        'owner': 'guest',
        'operation': 'group_root',
      });
      await storage.writePrivateFileBootstrap(record);
      final reopened = SecureStorageService();
      expect(await reopened.readPrivateFileBootstrap(), record);
      expect(jsonDecode(record), hasLength(3));
      expect(record.length, lessThan(128));
    },
  );
  test(
    'bootstrap survives service recreation and remains owner scoped',
    () async {
      final a = LocalDataIdentity.authenticated('synthetic-a');
      final b = LocalDataIdentity.authenticated('synthetic-b');
      final guest = SecureStorageService();
      final first = SecureStorageService(localDataIdentity: a);
      final other = SecureStorageService(localDataIdentity: b);
      await guest.writePrivateFileBootstrap('synthetic-guest');
      await first.writePrivateFileBootstrap('synthetic-a');
      expect(await other.readPrivateFileBootstrap(), isNull);
      expect(await guest.readPrivateFileBootstrap(), 'synthetic-guest');
      final reopened = SecureStorageService(localDataIdentity: a);
      expect(await reopened.readPrivateFileBootstrap(), 'synthetic-a');
      await reopened.deletePrivateFileBootstrap();
      expect(await first.readPrivateFileBootstrap(), isNull);
      expect(await guest.readPrivateFileBootstrap(), 'synthetic-guest');
    },
  );
}

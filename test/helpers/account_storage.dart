// SPDX-License-Identifier: MIT
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import 'mock_secure_storage_service.dart';

/// Physical account storage on a shared disk, using the canonical mock.
MockSecureStorageService accountStorage(
  Map<String, String> disk,
  LocalDataIdentity identity, {
  void Function(String)? beforeDelete,
  Future<void> Function(String)? beforeWrite,
}) {
  final storage = MockSecureStorageService();
  final namespace = SecureStorageService(localDataIdentity: identity);
  when(() => storage.localDataIdentity).thenReturn(identity);
  when(() => storage.physicalKeyForTesting(any())).thenAnswer(
    (i) =>
        namespace.physicalKeyForTesting(i.positionalArguments.first as String),
  );
  String key(Invocation i) =>
      namespace.physicalKeyForTesting(i.positionalArguments.first as String);
  when(() => storage.read(any())).thenAnswer((i) async => disk[key(i)]);
  when(() => storage.write(any(), any())).thenAnswer((i) async {
    await beforeWrite?.call(i.positionalArguments.first as String);
    disk[key(i)] = i.positionalArguments[1] as String;
  });
  when(() => storage.delete(any())).thenAnswer((i) async {
    beforeDelete?.call(i.positionalArguments.first as String);
    disk.remove(key(i));
  });
  return storage;
}

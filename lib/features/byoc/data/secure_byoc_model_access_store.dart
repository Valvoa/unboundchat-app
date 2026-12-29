// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../services/storage/secure_storage_service.dart';
import '../domain/model_access_choice.dart';

/// Both records are local and bound to the cloud journal's operation ID.
class SecureByocModelAccessStore implements ByocModelAccessStore {
  const SecureByocModelAccessStore(this.storage);
  final SecureStorageService storage;

  String _choice(String operationId) => 'byoc_model_choice_$operationId';
  String _key(String operationId) => 'byoc_model_key_$operationId';

  @override
  Future<ModelAccessChoice?> read(String operationId) async {
    final value = await storage.read(_choice(operationId));
    return value == null
        ? null
        : ModelAccessChoice.fromJson(jsonDecode(value) as Map<String, dynamic>);
  }

  @override
  Future<void> save(String operationId, ModelAccessChoice choice) =>
      storage.write(_choice(operationId), jsonEncode(choice.toJson()));
  // Keep prior versions until delivery/deletion, so publishing a new choice
  // cannot change the body of an existing uncertain credential request.
  static const _versionPrefix = 'byoc-key-versions-v1:';

  Map<String, dynamic> _versions(String? value) =>
      value != null && value.startsWith(_versionPrefix)
      ? jsonDecode(value.substring(_versionPrefix.length))
            as Map<String, dynamic>
      : {'': ?value};

  @override
  Future<String?> readKey(String operationId, {String? version}) async {
    final value = await storage.read(_key(operationId));
    return _versions(value)[version ?? ''] as String?;
  }

  @override
  Future<void> saveKey(
    String operationId,
    String key, {
    String? version,
  }) async {
    final versions = _versions(await storage.read(_key(operationId)));
    versions[version ?? ''] = key;
    await storage.write(
      _key(operationId),
      '$_versionPrefix${jsonEncode(versions)}',
    );
  }

  @override
  Future<void> deleteKey(String operationId) =>
      storage.delete(_key(operationId));
}

// SPDX-License-Identifier: MIT
part of 'private_file_manifest.dart';

final class _PublicationData {
  const _PublicationData(
    this.referenceId,
    this.kind,
    this.entityId,
    this.feature,
    this.reference,
    this.object,
    this.desired, {
    this.target,
  });
  final String referenceId;
  final PrivateFileLegacyFeature kind;
  final int entityId;
  // Fixed scalar tuples, never a feature group or arbitrarily sized ID list.
  final List<Object?> feature;
  final List<Object?>? reference;
  final List<Object?>? object;
  final List<int>? desired;
  final List<Object>? target;
  _LegacyFeatureSql get spec =>
      _legacyFeatures.singleWhere((s) => s.kind == kind);
  String encode() => jsonEncode({
    'version': 1,
    'referenceId': referenceId,
    'kind': kind.name,
    'entity': entityId,
    'feature': feature,
    'reference': reference,
    'object': object,
    'desired': desired,
    'target': target,
  });
  static _PublicationData decode(String raw) {
    if (utf8.encode(raw).length > 8192) {
      throw const FormatException('Publication tuple too large');
    }
    final d = jsonDecode(raw);
    if (d is! Map<String, dynamic> ||
        d.length != 9 ||
        d['version'] != 1 ||
        d['referenceId'] is! String ||
        d['entity'] is! int ||
        d['kind'] is! String) {
      throw const FormatException('Invalid publication tuple');
    }
    final id = PrivateFileLocator.fromReferenceId(
      d['referenceId'] as String,
    ).referenceId;
    final kinds = _legacyFeatures.where((s) => s.kind.name == d['kind']);
    if (kinds.length != 1) {
      throw const FormatException('Invalid publication feature');
    }
    final f = d['feature'];
    final r = d['reference'];
    final o = d['object'];
    final n = d['desired'];
    final t = d['target'];
    bool number(Object? v) => v is int && v >= 0;
    bool digest(Object? v) =>
        v is String && v.length == 64 && RegExp(r'^[0-9a-f]{64}$').hasMatch(v);
    if (f is! List ||
        f.length != 6 ||
        f[0] is! String ||
        utf8.encode(f[0] as String).length > 4096 ||
        (f[1] != null && !number(f[1])) ||
        (f[2] != null && (f[2] is! String || (f[2] as String).length > 128)) ||
        !number(f[3]) ||
        !number(f[4]) ||
        !const [0, 1].contains(f[5])) {
      throw const FormatException('Invalid publication feature values');
    }
    PrivateFileLocator.parseIfPrivate(f[0] as String);
    if (r != null &&
        (r is! List ||
            r.length != 6 ||
            !const ['legacy', 'private'].contains(r[0]) ||
            !number(r[1]) ||
            (r[0] == 'legacy' &&
                (r[2] is! String ||
                    r[2] != f[0] ||
                    !digest(r[3]) ||
                    r[4] != null ||
                    r[5] != null)) ||
            (r[0] == 'private' &&
                (r[2] != null ||
                    r[4] is! String ||
                    !number(r[5]) ||
                    f[0] != PrivateFileLocator.fromReferenceId(id).value ||
                    (r[3] != null && !digest(r[3])))))) {
      throw const FormatException('Invalid publication reference values');
    }
    if (o != null &&
        (o is! List ||
            o.length != 9 ||
            o[0] is! String ||
            !number(o[1]) ||
            !number(o[2]) ||
            !digest(o[3]) ||
            !digest(o[4]) ||
            !number(o[5]) ||
            (o[5] as int) < 128 ||
            o[6] != 1 ||
            o[7] != 1 ||
            o[8] != 'live')) {
      throw const FormatException('Invalid publication object values');
    }
    if ((PrivateFileLocator.parseIfPrivate(f[0] as String) != null) !=
            (r != null && r[0] == 'private') ||
        (r != null && r[0] == 'private') != (o != null) ||
        (o != null &&
            (r[4] != o[0] ||
                r[5] != o[1] ||
                (f[1] != null && f[1] != o[2]) ||
                (f[2] != null && f[2] != o[3]))) ||
        (r == null &&
            PrivateFileLocator.parseIfPrivate(f[0] as String) != null) ||
        (n != null &&
            (n is! List ||
                n.length != 3 ||
                !number(n[0]) ||
                !number(n[1]) ||
                !const [0, 1].contains(n[2])))) {
      throw const FormatException('Publication binding disagrees');
    }
    if (t != null) {
      if (t is! List ||
          t.length != 3 ||
          t[0] is! String ||
          !number(t[1]) ||
          !number(t[2]) ||
          (t[2] as int) > PrivateFileBinding.maximumLength) {
        throw const FormatException('Invalid immutable publication target');
      }
      PrivateFileLocator.fromReferenceId(t[0] as String);
    }
    final spec = kinds.single;
    if ((spec.length == 'NULL' && f[1] != null) ||
        (spec.hash == 'NULL' && f[2] != null) ||
        (spec.version == '0' && f[3] != 0) ||
        (spec.revision == '0' && f[4] != 0) ||
        (spec.deleted == '0' && f[5] != 0) ||
        (n != null &&
            ((spec.version == '0' && n[0] != 0) ||
                (spec.revision == '0' && n[1] != 0) ||
                (spec.deleted == '0' && n[2] != 0)))) {
      throw const FormatException(
        'Publication static feature columns disagree',
      );
    }
    if (o != null) {
      PrivateFileLocator.fromReferenceId(o[0] as String);
    }
    return _PublicationData(
      id,
      kinds.single.kind,
      d['entity'] as int,
      List<Object?>.from(f),
      r == null ? null : List<Object?>.from(r),
      o == null ? null : List<Object?>.from(o),
      n == null ? null : List<int>.from(n),
      target: t == null ? null : List<Object>.from(t),
    );
  }
}

final class _CapturedPublication implements PrivateFilePublicationExpectation {
  _CapturedPublication(this.manifest, this.generation, this.data);
  final PrivateFileManifest manifest;
  final int generation;
  final _PublicationData data;
  @override
  String get referenceId => data.referenceId;
  @override
  PrivateFileLegacyFeature get feature => data.kind;
  @override
  int get entityId => data.entityId;
}

final class _PublicationReceipt implements PrivateFilePublicationReceipt {
  const _PublicationReceipt(
    this.locator,
    this.referenceVersion,
    this.featureVersion,
    this.revision,
  );
  @override
  final String locator;
  @override
  final int referenceVersion;
  @override
  final int featureVersion;
  @override
  final int revision;
}

/// An actually reread graph outcome; uncertainty produces no disposition.
enum PrivateFilePreparedDisposition { unpublished, committed }

/// Inactive reference resolution and typed replacement in the captured DB.
extension PrivateFileReferencePublication on PrivateFileManifest {
  void _requirePublicationOwner() {
    owner.requirePublicationAdmission();
    if (_db.localDataIdentity != owner.identity ||
        _bootstrap.localDataIdentity != owner.identity) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  Future<T> _publicationStep<T>(Future<T> Function() work) async {
    _requirePublicationOwner();
    final value = await work();
    _requirePublicationOwner();
    return value;
  }

  Future<T> _readPublication<T>(bool fresh, Future<T> Function() work) =>
      fresh ? _publicationStep(work) : work();

  Future<List<Object?>> _featureValues(
    _LegacyFeatureSql spec,
    int entity, {
    bool fresh = false,
  }) async {
    final rows = await _readPublication(
      fresh,
      () => _rows('${spec.projection} WHERE id=?', [entity]),
    );
    if (rows.length != 1) {
      throw StateError('Publication feature unavailable');
    }
    final f = rows.single;
    return [
      f.read<String>('locator'),
      f.readNullable<int>('length'),
      f.readNullable<String>('hash'),
      f.read<int>('version'),
      f.read<int>('revision'),
      f.read<int>('deleted'),
    ];
  }

  Future<List<Object?>?> _referenceValues(
    String id,
    _LegacyFeatureSql spec,
    int entity, {
    bool fresh = false,
  }) async {
    final rows = await _readPublication(
      fresh,
      () => _rows(
        'SELECT * FROM private_file_references '
        'WHERE owner_namespace=? AND reference_id=?',
        [owner.namespace, id],
      ),
    );
    if (rows.isEmpty) {
      final collision = await _readPublication(
        fresh,
        () => _rows(
          'SELECT reference_id FROM private_file_references '
          "WHERE owner_namespace=? AND owner_kind=? AND entity_id=? AND slot='bytes' LIMIT 1",
          [owner.namespace, spec.kind.name, entity.toString()],
        ),
      );
      if (collision.isNotEmpty) {
        throw StateError('Publication reference identity changed');
      }
      return null;
    }
    final r = rows.single;
    if (r.read<String>('owner_kind') != spec.kind.name ||
        r.read<String>('entity_id') != entity.toString() ||
        r.read<String>('slot') != 'bytes') {
      throw StateError('Publication reference feature changed');
    }
    final disposition = PrivateFileReferenceDisposition.parse(
      r.read<String>('storage_kind'),
    );
    if (disposition == PrivateFileReferenceDisposition.retired) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    return [
      r.read<String>('storage_kind'),
      r.read<int>('reference_version'),
      r.readNullable<String>('legacy_locator'),
      r.readNullable<String>('source_fingerprint'),
      r.readNullable<String>('object_id'),
      r.readNullable<int>('revision'),
    ];
  }

  Future<List<Object?>?> _objectValues(
    List<Object?>? reference, {
    bool fresh = false,
  }) async {
    if (reference == null || reference[0] != 'private') {
      return null;
    }
    final rows = await _readPublication(
      fresh,
      () => _rows(
        'SELECT * FROM private_file_objects '
        'WHERE owner_namespace=? AND object_id=? AND revision=?',
        [owner.namespace, reference[4], reference[5]],
      ),
    );
    if (rows.length != 1) {
      throw StateError('Publication original object unavailable');
    }
    final o = rows.single;
    if (o.read<int>('format_version') != 1) {
      throw const PrivateFileException(
        AppErrorCode.privateFileFormatUnsupported,
      );
    }
    if (o.read<int>('key_id') != 1) {
      throw const PrivateFileException(AppErrorCode.privateFileKeyUnavailable);
    }
    return [
      o.read<String>('object_id'),
      o.read<int>('revision'),
      o.read<int>('logical_length'),
      o.readNullable<String>('logical_sha256'),
      o.readNullable<String>('ciphertext_sha256'),
      o.readNullable<int>('ciphertext_length'),
      o.read<int>('format_version'),
      o.read<int>('key_id'),
      o.read<String>('state'),
    ];
  }

  /// Captures one existing static feature row and exact reference/live object.
  /// The result authorizes only this manifest and original admission generation.
  Future<PrivateFilePublicationExpectation> capturePreparedPublication({
    required String referenceId,
    required PrivateFileLegacyFeature feature,
    required int entityId,
  }) => _run(() async {
    final id = PrivateFileLocator.fromReferenceId(referenceId).referenceId;
    final spec = _legacyFeatures.singleWhere((s) => s.kind == feature);
    final f = await _publicationStep(
      () => _featureValues(spec, entityId, fresh: true),
    );
    final r = await _publicationStep(
      () => _referenceValues(id, spec, entityId, fresh: true),
    );
    final o = await _publicationStep(() => _objectValues(r, fresh: true));
    final data = _PublicationData.decode(
      _PublicationData(id, feature, entityId, f, r, o, null).encode(),
    );
    return _CapturedPublication(this, owner.generation, data);
  });

  Future<void> _assertOriginalPublication(
    _PublicationData d, {
    bool fresh = false,
    void Function()? check,
  }) async {
    Future<T> read<T>(Future<T> Function() work) =>
        fresh ? _workspaceStep(work, check) : work();
    final f = await read(
      () => _featureValues(d.spec, d.entityId, fresh: fresh),
    );
    final r = await read(
      () => _referenceValues(d.referenceId, d.spec, d.entityId, fresh: fresh),
    );
    final o = await read(() => _objectValues(r, fresh: fresh));
    if (jsonEncode([f, r, o]) !=
        jsonEncode([d.feature, d.reference, d.object])) {
      throw StateError('Publication original tuple changed');
    }
  }

  _PublicationData _publicationData(QueryRow row) {
    final data = _PublicationData.decode(
      row.read<String>('expected_references_json'),
    );
    if (row.read<String>('kind') != 'preparedPublication' ||
        row.readNullable<String>('reference_id') !=
            (data.reference == null ? null : data.referenceId) ||
        row.readNullable<int>('expected_reference_version') !=
            data.reference?[1] ||
        row.readNullable<String>('source_locator') != null ||
        row.readNullable<String>('source_fingerprint') != null ||
        data.target == null ||
        row.read<String>('target_object_id') != data.target![0] ||
        row.read<int>('target_revision') != data.target![1] ||
        (const [
              'committed',
              'deletePending',
              'done',
            ].contains(row.read<String>('phase')) &&
            data.desired == null)) {
      throw StateError('Publication journal disagrees');
    }
    return data;
  }

  /// Prewrites a v3 bootstrap and bounded exact tuple before any native bytes.
  /// A new reference keeps the operation FK null until the atomic publication.
  Future<void> planPreparedPublication(
    String id,
    PrivateFileBinding binding,
    PrivateFilePublicationExpectation expectation,
  ) => _run(() async {
    owner.requirePublicationAdmission();
    if (expectation is! _CapturedPublication ||
        !identical(expectation.manifest, this) ||
        expectation.generation != owner.generation ||
        binding.owner != owner.identity) {
      throw StateError('Publication captured owner changed');
    }
    _id(id);
    PrivateFileLocator.fromReferenceId(binding.objectId);
    final original = expectation.data;
    final data = _PublicationData(
      original.referenceId,
      original.kind,
      original.entityId,
      original.feature,
      original.reference,
      original.object,
      null,
      target: [binding.objectId, binding.revision, binding.logicalLength],
    );
    final pending = await _publicationStep(() => hasUnsettledPrivateWork());
    if (pending) {
      throw StateError('Private file recovery required');
    }
    final raw = jsonEncode({
      'version': 3,
      'owner': owner.namespace,
      'operation': id,
    });
    // No native work can start before this planning Future returns. Reconcile
    // the actual SQL outcome on failure, including a lost COMMIT acknowledgement.
    try {
      await _publicationStep(() => _writeBootstrap(raw));
      await _publicationStep(
        () => _transaction(() async {
          await _publicationStep(
            () => _assertOriginalPublication(data, fresh: true),
          );
          await _publicationStep(
            () => _statement(
              'INSERT INTO private_file_objects '
              '(owner_namespace,object_id,revision,logical_length) VALUES (?,?,?,?)',
              [
                owner.namespace,
                binding.objectId,
                binding.revision,
                binding.logicalLength,
              ],
            ),
          );
          await _publicationStep(
            () => _statement(
              'INSERT INTO private_file_operations '
              '(owner_namespace,operation_id,process_nonce,graph_generation,kind,reference_id,'
              'expected_reference_version,expected_references_json,target_object_id,target_revision) '
              "VALUES (?,?,?,?,'preparedPublication',?,?,?,?,?)",
              [
                owner.namespace,
                id,
                owner.processNonce,
                owner.generation,
                data.reference == null ? null : data.referenceId,
                data.reference?[1],
                data.encode(),
                binding.objectId,
                binding.revision,
              ],
            ),
          );
        }),
      );
    } catch (error, stackTrace) {
      await _retireFailedPublicationPlan(id, binding, data, raw);
      Error.throwWithStackTrace(error, stackTrace);
    }
  });

  /// This invocation has not dispatched native bytes. Only its exact bootstrap
  /// and a proved absent SQL target, or its exact committed plan, may retire.
  /// Restart recovery deliberately cannot infer this from a missing journal.
  Future<void> _retireFailedPublicationPlan(
    String id,
    PrivateFileBinding binding,
    _PublicationData data,
    String raw,
  ) async {
    if (await _readBootstrap() != raw) return;
    final planned = await _transaction(() async {
      final rows = await _rows(
        'SELECT * FROM private_file_operations WHERE operation_id=?',
        [id],
      );
      if (rows.isNotEmpty) {
        final operation = await _operation(id);
        if (rows.length != 1 ||
            operation.read<String>('phase') != 'planned' ||
            _publicationData(operation).encode() != data.encode()) {
          throw StateError('Failed publication plan ownership unknown');
        }
        await preparedDisposition(id);
        return true;
      }
      final debt = await _rows(
        'SELECT EXISTS(SELECT 1 FROM private_file_objects WHERE owner_namespace=? AND object_id=? AND revision=?) '
        "OR EXISTS(SELECT 1 FROM private_file_leases WHERE operation_id=? OR (owner_namespace=? AND state!='closed')) "
        'OR EXISTS(SELECT 1 FROM private_file_references WHERE owner_namespace=? AND object_id=? AND revision=?) '
        "OR EXISTS(SELECT 1 FROM private_file_operations WHERE owner_namespace=? AND phase NOT IN ('done','aborted')) AS debt",
        [
          owner.namespace,
          binding.objectId,
          binding.revision,
          id,
          owner.namespace,
          owner.namespace,
          binding.objectId,
          binding.revision,
          owner.namespace,
        ],
      );
      if (debt.single.read<int>('debt') != 0) {
        throw StateError('Failed publication plan SQL outcome unknown');
      }
      return false;
    });
    if (planned) {
      // The commit was real even though its acknowledgement failed. Apply the
      // normal nonpublication proof and terminal CAS, without inventing a rollback.
      await retirePreparedBytes(id, (disposition, target) async {
        if (disposition != PrivateFilePreparedDisposition.unpublished) {
          throw StateError('Failed publication plan unexpectedly published');
        }
      });
      await finishAbort(id);
    } else if (await _readBootstrap() == raw) {
      await _clearBootstrap();
    }
  }

  /// Resolve only this captured namespace's exact reference and actual feature.
  /// Stream/path preparation retains the enclosing journal through consumer
  /// lease admission and full authentication, before anything can be delivered.
  Future<PrivateFileTarget> resolvePrivateLocator(String raw) => _run(() async {
    final id = PrivateFileLocator.parse(raw).referenceId;
    final refs = await _publicationStep(
      () => _rows(
        'SELECT * FROM private_file_references '
        "WHERE owner_namespace=? AND reference_id=? AND storage_kind='private'",
        [owner.namespace, id],
      ),
    );
    if (refs.length != 1) {
      throw StateError('Private reference unavailable');
    }
    final r = refs.single;
    final spec = _legacyFeatures.singleWhere(
      (s) => s.kind.name == r.read<String>('owner_kind'),
    );
    final entity = _migrationFeatureEntity(r.read<String>('entity_id'));
    final f = await _publicationStep(
      () => _featureValues(spec, entity, fresh: true),
    );
    final values = await _publicationStep(
      () => _referenceValues(id, spec, entity, fresh: true),
    );
    final object = await _publicationStep(
      () => _objectValues(values, fresh: true),
    );
    _PublicationData.decode(
      _PublicationData(id, spec.kind, entity, f, values, object, null).encode(),
    );
    if (f[5] != 0) {
      throw StateError('Private feature is deleted');
    }
    final binding = PrivateFileBinding(
      owner: owner.identity,
      objectId: object![0] as String,
      revision: object[1] as int,
      logicalLength: object[2] as int,
    );
    final target = await _publicationStep(() => liveTarget(binding));
    if (target?.proof == null) {
      throw StateError('Private object proof unavailable');
    }
    return target!;
  });

  /// The current alias snapshot and actual consumer admission share this SQL
  /// transaction. External feature writers cannot switch the alias between
  /// resolution and the durable lease that protects its immutable content.
  Future<T> withResolvedPrivateLocator<T>(
    String raw,
    Future<T> Function(PrivateFileTarget) prepareConsumer,
  ) => _run(
    () => _publicationStep(
      () => _transaction(() async {
        final target = await resolvePrivateLocator(raw);
        return _publicationStep(() => prepareConsumer(target));
      }),
    ),
  );

  /// Classifies the actual owned journal; it grants no publication authority.
  Future<bool> isPreparedPublication(String id) => _run(
    () async =>
        (await _operation(id)).read<String>('kind') == 'preparedPublication',
  );

  Future<PrivateFileTarget> _preparedTarget(
    QueryRow operation,
    _PublicationData data, {
    bool fresh = false,
  }) async {
    final target = await _readPublication(
      fresh,
      () => pendingTarget(operation.read<String>('operation_id')),
    );
    if (jsonEncode([
              target.binding.objectId,
              target.binding.revision,
              target.binding.logicalLength,
            ]) !=
            jsonEncode(data.target) ||
        target.formatVersion != 1 ||
        target.keyId != 1) {
      throw StateError('Publication immutable target changed');
    }
    return target;
  }

  Future<void> _assertPublishedPublication(
    QueryRow operation,
    _PublicationData d, {
    bool fresh = false,
  }) async {
    final n = d.desired;
    if (n == null) {
      throw StateError('Publication commit receipt missing');
    }
    final target = await _preparedTarget(operation, d, fresh: fresh);
    if (target.proof == null ||
        target.formatVersion != 1 ||
        target.keyId != 1) {
      throw StateError('Publication target proof unavailable');
    }
    final ref = await _referenceValues(
      d.referenceId,
      d.spec,
      d.entityId,
      fresh: fresh,
    );
    final f = await _featureValues(d.spec, d.entityId, fresh: fresh);
    final expectedFeature = [
      PrivateFileLocator.fromReferenceId(d.referenceId).value,
      d.spec.length == 'NULL' ? null : target.binding.logicalLength,
      d.spec.hash == 'NULL' ? null : target.proof!.logicalSha256,
      n[0],
      n[1],
      n[2],
    ];
    final nextVersion = d.reference == null ? 0 : (d.reference![1] as int) + 1;
    final expectedRef = [
      'private',
      nextVersion,
      null,
      null,
      target.binding.objectId,
      target.binding.revision,
    ];
    if (jsonEncode(f) != jsonEncode(expectedFeature) ||
        jsonEncode(ref) != jsonEncode(expectedRef)) {
      throw StateError('Published feature or reference changed');
    }
    final o = await _objectValues(ref, fresh: fresh);
    _PublicationData.decode(
      _PublicationData(
        d.referenceId,
        d.kind,
        d.entityId,
        f,
        ref,
        o,
        n,
      ).encode(),
    );
  }

  /// Joins exact feature/reference/object/journal CAS in one real transaction.
  /// No callback result or separate manifest commit can publish ordinary success.
  Future<PrivateFilePublicationReceipt> commitPreparedPublication(
    String id, {
    required int featureVersion,
    required int revision,
    required bool deleted,
  }) => _run(() async {
    owner.requirePublicationAdmission();
    final result = await _publicationStep(
      () => _transaction(() async {
        final op = await _publicationStep(() => _operation(id));
        final d = _publicationData(op);
        final spec = d.spec;
        if (op.read<String>('phase') != 'verified' ||
            d.desired != null ||
            featureVersion < 0 ||
            revision < 0 ||
            (spec.version == '0' && featureVersion != 0) ||
            (spec.revision == '0' && revision != 0) ||
            (spec.deleted == '0' && deleted)) {
          throw StateError('Invalid feature publication state');
        }
        await _publicationStep(
          () => _assertOriginalPublication(d, fresh: true),
        );
        final target = await _publicationStep(
          () => _preparedTarget(op, d, fresh: true),
        );
        if (target.proof == null ||
            target.formatVersion != 1 ||
            target.keyId != 1 ||
            owner.hasRetainedNativeHandles) {
          throw StateError('Publication not authenticated or settled');
        }
        final leases = await _publicationStep(
          () => _rows(
            "SELECT lease_id FROM private_file_leases "
            "WHERE owner_namespace=? AND operation_id=? AND state!='closed' LIMIT 1",
            [owner.namespace, id],
          ),
        );
        if (leases.isNotEmpty) {
          throw StateError('Publication producer unsettled');
        }
        final setters = <String>['${spec.locator}=?'];
        final args = <Object?>[
          PrivateFileLocator.fromReferenceId(d.referenceId).value,
        ];
        for (final column in [
          (spec.length, target.binding.logicalLength),
          (spec.hash, target.proof!.logicalSha256),
          (spec.version, featureVersion),
          (spec.revision, revision),
          (spec.deleted, deleted ? 1 : 0),
        ]) {
          if (column.$1 != 'NULL' && column.$1 != '0') {
            setters.add('${column.$1}=?');
            args.add(column.$2);
          }
        }
        final changed = await _publicationStep(
          () => _update(
            'UPDATE ${spec.table} SET ${setters.join(',')} '
            'WHERE id=? AND ${spec.locator} IS ? AND ${spec.length} IS ? AND ${spec.hash} IS ? '
            'AND ${spec.version} IS ? AND ${spec.revision} IS ? AND ${spec.deleted} IS ?',
            [...args, d.entityId, ...d.feature],
          ),
        );
        if (changed != 1) {
          throw StateError('Feature publication CAS changed');
        }
        final ref = d.reference;
        if (ref == null) {
          await _publicationStep(
            () => _statement(
              'INSERT INTO private_file_references '
              '(owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) '
              "VALUES (?,?,?,?,'bytes','private',?,?)",
              [
                owner.namespace,
                d.referenceId,
                d.kind.name,
                d.entityId.toString(),
                target.binding.objectId,
                target.binding.revision,
              ],
            ),
          );
        } else {
          final changed = await _publicationStep(
            () => _update(
              "UPDATE private_file_references SET storage_kind='private',"
              'legacy_locator=NULL,source_fingerprint=NULL,object_id=?,revision=?,reference_version=reference_version+1 '
              "WHERE owner_namespace=? AND reference_id=? AND owner_kind=? AND entity_id=? AND slot='bytes' "
              'AND storage_kind IS ? AND reference_version IS ? AND legacy_locator IS ? '
              'AND source_fingerprint IS ? AND object_id IS ? AND revision IS ?',
              [
                target.binding.objectId,
                target.binding.revision,
                owner.namespace,
                d.referenceId,
                d.kind.name,
                d.entityId.toString(),
                ...ref,
              ],
            ),
          );
          if (changed != 1) {
            throw StateError('Reference publication CAS changed');
          }
        }
        final next = _PublicationData(
          d.referenceId,
          d.kind,
          d.entityId,
          d.feature,
          d.reference,
          d.object,
          [featureVersion, revision, deleted ? 1 : 0],
          target: d.target,
        );
        final journal = await _publicationStep(
          () => _update(
            'UPDATE private_file_operations SET expected_references_json=? '
            "WHERE owner_namespace=? AND operation_id=? AND phase='verified' AND expected_references_json=?",
            [next.encode(), owner.namespace, id, d.encode()],
          ),
        );
        if (journal != 1) {
          throw StateError('Publication journal CAS changed');
        }
        final live = await _publicationStep(
          () => _update(
            "UPDATE private_file_objects SET state='live' "
            "WHERE owner_namespace=? AND object_id=? AND revision=? AND state='verified' AND logical_length=? "
            'AND logical_sha256=? AND ciphertext_sha256=? AND ciphertext_length=? AND format_version=1 AND key_id=1',
            [
              owner.namespace,
              target.binding.objectId,
              target.binding.revision,
              target.binding.logicalLength,
              target.proof!.logicalSha256,
              target.proof!.ciphertextSha256,
              target.proof!.ciphertextLength,
            ],
          ),
        );
        if (live != 1) {
          throw StateError('Object publication CAS changed');
        }
        await _publicationStep(() => _transition(id, 'verified', 'committed'));
        final committed = await _publicationStep(() => _operation(id));
        await _publicationStep(
          () => _assertPublishedPublication(committed, next, fresh: true),
        );
        return _PublicationReceipt(
          PrivateFileLocator.fromReferenceId(d.referenceId).value,
          ref == null ? 0 : (ref[1] as int) + 1,
          featureVersion,
          revision,
        );
      }),
    );
    return result;
  });

  /// Cleanup authority comes from the actually read journal/object/ref graph.
  /// A failed transaction Future alone cannot prove it rolled back. Unknown,
  /// missing or divergent original/committed tuples retain bootstrap and bytes.
  Future<PrivateFilePreparedDisposition> preparedDisposition(
    String id,
  ) => _run(() async {
    final op = await _operation(id);
    final d = _publicationData(op);
    final phase = op.read<String>('phase');
    if (const ['committed', 'deletePending', 'done'].contains(phase)) {
      await _assertPublishedPublication(op, d);
      return PrivateFilePreparedDisposition.committed;
    }
    if (!const [
          'planned',
          'written',
          'verified',
          'abortPending',
          'aborted',
        ].contains(phase) ||
        d.desired != null) {
      throw StateError('Publication settlement unknown');
    }
    // Reread the original feature/reference authority even when a legitimate
    // competing CAS changed it. Do not overwrite that row. A complete current
    // tuple plus precommit journal/nonlive target/zero target refs proves this
    // candidate never published; a missing/divergent authority remains debt.
    final f = await _featureValues(d.spec, d.entityId);
    final r = await _referenceValues(d.referenceId, d.spec, d.entityId);
    final o = await _objectValues(r);
    _PublicationData.decode(
      _PublicationData(
        d.referenceId,
        d.kind,
        d.entityId,
        f,
        r,
        o,
        null,
      ).encode(),
    );
    final rows = await _rows(
      'SELECT state,logical_length,format_version,key_id,(SELECT COUNT(*) FROM private_file_references r '
      'WHERE r.owner_namespace=o.owner_namespace AND r.object_id=o.object_id AND r.revision=o.revision) borrowed '
      ', (SELECT COUNT(*) FROM private_file_leases l WHERE l.owner_namespace=o.owner_namespace '
      "AND l.object_id=o.object_id AND l.revision=o.revision AND l.state!='closed') unsettled "
      'FROM private_file_objects o WHERE owner_namespace=? AND object_id=? AND revision=?',
      [
        owner.namespace,
        op.read<String>('target_object_id'),
        op.read<int>('target_revision'),
      ],
    );
    if (rows.length != 1 ||
        rows.single.read<int>('logical_length') != d.target![2] ||
        rows.single.read<int>('format_version') != 1 ||
        rows.single.read<int>('key_id') != 1 ||
        !const [
          'planned',
          'verified',
        ].contains(rows.single.read<String>('state')) ||
        rows.single.read<int>('borrowed') != 0 ||
        rows.single.read<int>('unsettled') != 0) {
      throw StateError('Publication object authority unknown');
    }
    return PrivateFilePreparedDisposition.unpublished;
  });

  /// Reads the exact owned journal phase for joined cleanup, never age-based.
  Future<String> preparedPhase(String id) =>
      _run(() async => (await _operation(id)).read<String>('phase'));

  /// Records producer settlement only after the caller joined native close.
  Future<void> closeProducerIfPresent(String id) => _run(() async {
    _publicationData(await _operation(id));
    final leases = await _rows(
      "SELECT lease_id FROM private_file_leases WHERE owner_namespace=? "
      "AND operation_id=? AND kind='producer' AND state!='closed'",
      [owner.namespace, id],
    );
    if (leases.isNotEmpty) {
      await closeProducer(id);
    }
  });

  /// Serialize the actual graph proof and exact native byte retirement with
  /// external SQL writers. This callback grants no publication authority.
  /// Bootstrap retirement remains outside and after this transaction joins.
  Future<PrivateFilePreparedDisposition> retirePreparedBytes(
    String id,
    Future<void> Function(PrivateFilePreparedDisposition, PrivateFileTarget)
    retire,
  ) => _run(
    () => _transaction(() async {
      if (owner.hasRetainedNativeHandles) {
        throw StateError('Publication native ownership unsettled');
      }
      await closeProducerIfPresent(id);
      final disposition = await preparedDisposition(id);
      final operation = await _operation(id);
      final target = await _preparedTarget(
        operation,
        _publicationData(operation),
      );
      final phase = await preparedPhase(id);
      if (disposition == PrivateFilePreparedDisposition.unpublished &&
          phase != 'aborted' &&
          phase != 'abortPending') {
        await markAbortPending(id, AppErrorCode.privateFileManifestInvalid);
      }
      await retire(disposition, target);
      return disposition;
    }),
  );
}

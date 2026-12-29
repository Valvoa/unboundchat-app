// SPDX-License-Identifier: MIT
part of 'private_file_manifest.dart';

/// Persisted states are explicit. Retired references never resolve to a path.
enum PrivateFileReferenceDisposition {
  legacy,
  privateObject,
  retired;

  /// Refuses unknown persisted states instead of treating them as legacy.
  static PrivateFileReferenceDisposition parse(String value) => switch (value) {
    'legacy' => legacy,
    'private' => privateObject,
    'retired' => retired,
    _ => throw const PrivateFileException(
      AppErrorCode.privateFileManifestInvalid,
    ),
  };
}

/// An exact selected row in the original DB and admission generation. No caller
/// can construct a capture or declare a successful feature mutation.
final class PrivateWorkspaceRetirementCapture {
  PrivateWorkspaceRetirementCapture._(this._read, [this._mutation]);
  final PrivateWorkspaceReadCapture _read;
  final _WorkspaceRetirementMutation? _mutation;
}

// Captured only alongside the feature row in the original transaction. The
// caller supplies actor/time; it cannot supply pending-sync or a CAS result.
final class _WorkspaceRetirementMutation {
  const _WorkspaceRetirementMutation(this.actor, this.epoch, this.pending);
  final String actor;
  final int epoch;
  final int pending;
  List<Object?> get tuple => [actor, epoch, pending];
  static _WorkspaceRetirementMutation decode(Object? value) {
    if (value is! List ||
        value.length != 3 ||
        value[0] is! String ||
        !PrivateWorkspaceActor.values.any((a) => a.name == value[0]) ||
        value[1] is! int ||
        (value[1] as int) < 0 ||
        (value[2] != 0 && value[2] != 1)) {
      throw const FormatException('Invalid retirement mutation');
    }
    return _WorkspaceRetirementMutation(
      value[0] as String,
      value[1] as int,
      value[2] as int,
    );
  }
}

/// A logical SQL retirement receipt. This does not assert physical erasure.
final class PrivateFileLogicalRetirement {
  PrivateFileLogicalRetirement._(
    this.referenceId,
    this.referenceVersion,
    this.binding,
    this.physicalRemovalPending,
  );
  final String referenceId;
  final int referenceVersion;
  final PrivateFileBinding binding;
  final bool physicalRemovalPending;
}

final class _ReferenceRetirementReceipt {
  const _ReferenceRetirementReceipt(
    this.owner,
    this.operation,
    this.original,
    this.workspace,
    this.postFeature,
    this.referenceVersion, [
    this.mutation,
  ]);
  final String owner;
  final String operation;
  final _PublicationData original;
  final List<Object?> workspace;
  final List<Object?>? postFeature;
  final int referenceVersion;
  final _WorkspaceRetirementMutation? mutation;
  String encode() => jsonEncode({
    'version': mutation == null ? 1 : 2,
    'owner': owner,
    'operation': operation,
    'original': original.encode(),
    'workspace': workspace,
    'postFeature': postFeature,
    'referenceVersion': referenceVersion,
    if (mutation != null) 'mutation': mutation!.tuple,
  });
  String get digest => crypto.sha256.convert(utf8.encode(encode())).toString();

  static String operationId(String owner, String reference, int version) =>
      'retirement_${crypto.sha256.convert(utf8.encode(jsonEncode([owner, reference, version])))}';

  static _ReferenceRetirementReceipt decode(String raw, String owner) {
    if (raw.length > 8192 || utf8.encode(raw).length > 8192) {
      throw const FormatException('Retirement receipt too large');
    }
    final d = jsonDecode(raw);
    if (d is! Map<String, dynamic> ||
        !const [1, 2].contains(d['version']) ||
        d.length != (d['version'] == 1 ? 7 : 8) ||
        (d['version'] == 1 && d.containsKey('mutation')) ||
        d['owner'] != owner ||
        d['operation'] is! String ||
        d['original'] is! String ||
        d['referenceVersion'] is! int) {
      throw const FormatException('Invalid retirement receipt');
    }
    final original = _PublicationData.decode(d['original'] as String);
    final reference = original.reference;
    final w = d['workspace'];
    final post = d['postFeature'];
    final history = original.kind == PrivateFileLegacyFeature.workspaceRevision;
    final mutation = d['version'] == 2
        ? _WorkspaceRetirementMutation.decode(d['mutation'])
        : null;
    if (history && mutation != null) {
      throw const FormatException('History cannot carry a head mutation');
    }
    if (reference == null ||
        reference[0] != 'private' ||
        original.object == null ||
        !const [
          PrivateFileLegacyFeature.workspaceHead,
          PrivateFileLegacyFeature.workspaceRevision,
        ].contains(original.kind) ||
        original.desired != null ||
        original.target != null ||
        (d['referenceVersion'] as int) <= 0 ||
        d['referenceVersion'] != (reference[1] as int) + 1 ||
        d['operation'] !=
            operationId(
              owner,
              original.referenceId,
              d['referenceVersion'] as int,
            ) ||
        w is! List ||
        w.length != 20 ||
        w[0] is! int ||
        w[1] is! String ||
        w[2] is! String ||
        w[5] is! String ||
        (w[3] != null && w[3] is! int) ||
        (w[4] != null && w[4] is! int) ||
        w[6] is! String ||
        w[7] is! int ||
        w[8] is! int ||
        w[9] is! int ||
        w[12] != original.entityId ||
        w[13] != original.feature[4] ||
        w[14] != original.feature[0] ||
        w[15] != original.feature[1] ||
        w[16] != original.feature[2] ||
        w[18] is! String ||
        w[19] is! int ||
        (history
            ? post != null
            : (post is! List ||
                  jsonEncode(post) !=
                      jsonEncode([
                        ...original.feature.take(3),
                        (original.feature[3] as int) +
                            (mutation?.pending == 1 ? 0 : 1),
                        original.feature[4],
                        1,
                      ])))) {
      throw const FormatException('Retirement binding disagrees');
    }
    if ((w[0] as int) <= 0 ||
        (w[7] as int) < 1 ||
        (w[8] as int) < 0 ||
        (w[9] as int) < 0 ||
        (w[19] as int) < 0 ||
        !PrivateWorkspaceKind.values.any((kind) => kind.name == w[6])) {
      throw const FormatException('Retirement metadata invalid');
    }
    final scope = PrivateWorkspaceScope.values.byName(w[2] as String);
    PrivateWorkspaceReadSelection(
      scope: scope,
      scopeId: scope == PrivateWorkspaceScope.project
          ? w[3] as int?
          : scope == PrivateWorkspaceScope.chat
          ? w[4] as int?
          : null,
      path: w[5] as String,
      expectedFileUuid: w[1] as String,
      expectedCurrentRevision: w[7] as int,
      historicalRevision: w[13] as int,
    );
    if ((scope != PrivateWorkspaceScope.project && w[3] != null) ||
        (scope != PrivateWorkspaceScope.chat && w[4] != null) ||
        (!history && w[0] != w[12]) ||
        (!history && w[7] != original.feature[4]) ||
        (!history && w[8] != original.feature[3]) ||
        (w[10] != null && w[10] is! int) ||
        (w[11] != null && w[11] is! int) ||
        (w[17] != null &&
            (w[17] is! String ||
                ((w[17] as String).length > 127 ||
                    (w[17] as String).contains('\r') ||
                    (w[17] as String).contains('\n')))) ||
        (w[18] as String).length > 32) {
      throw const FormatException('Retirement scope disagrees');
    }
    return _ReferenceRetirementReceipt(
      owner,
      d['operation'] as String,
      original,
      List<Object?>.from(w),
      post == null ? null : List<Object?>.from(post),
      d['referenceVersion'] as int,
      mutation,
    );
  }
}

/// Typed logical retirement and immutable receipt verification. The physical
/// cleaner is separate: remaining aliases and native leases still protect bytes.
extension PrivateFileReferenceRetirement on PrivateFileManifest {
  /// Captures one exact original scoped feature/reference/object tuple.
  Future<PrivateWorkspaceRetirementCapture> captureWorkspaceRetirement(
    PrivateWorkspaceReadSelection selection, {
    PrivateWorkspaceDeletion? mutation,
    void Function()? checkCurrent,
  }) => _run(
    () => _workspaceStep(
      () => _transaction(() async {
        final read = await _captureWorkspaceRead(selection, checkCurrent);
        if (mutation == null) return PrivateWorkspaceRetirementCapture._(read);
        if (selection.historicalRevision != null) {
          throw const PrivateFileException(
            AppErrorCode.privateFileBindingInvalid,
          );
        }
        final rows = await _workspaceStep(
          () => _rows('SELECT pending_sync FROM workspace_files WHERE id=?', [
            read._tuple[0],
          ]),
          checkCurrent,
        );
        return PrivateWorkspaceRetirementCapture._(
          read,
          _WorkspaceRetirementMutation(
            mutation.actor.name,
            mutation.epochSeconds,
            rows.single.read<int>('pending_sync'),
          ),
        );
      }),
      checkCurrent,
    ),
  );

  /// Joins one logical feature/reference retirement without claiming erasure.
  Future<PrivateFileLogicalRetirement> retireWorkspaceReference(
    PrivateWorkspaceRetirementCapture captured, {
    void Function()? checkCurrent,
  }) async => (await retireWorkspaceReferences([
    captured,
  ], checkCurrent: checkCurrent)).single;

  /// One original DB transaction for at most128 exact captures. All original
  /// scope/UUID/revision/reference/object tuples are rechecked before the first
  /// mutation, so retiring a head cannot hide a stale history capture in a batch.
  Future<List<PrivateFileLogicalRetirement>> retireWorkspaceReferences(
    List<PrivateWorkspaceRetirementCapture> captures, {
    void Function()? checkCurrent,
  }) {
    if (captures.isEmpty || captures.length > 128) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    final selected = List<PrivateWorkspaceRetirementCapture>.unmodifiable(
      captures,
    );
    return _run(
      () => _workspaceStep(
        () => _transaction(() async {
          final references = <String>{};
          for (final captured in selected) {
            await _assertWorkspaceReadCapture(captured._read, checkCurrent);
            await _assertRetirementMutation(captured, checkCurrent);
            final id = PrivateFileLocator.parse(
              captured._read._tuple[14] as String,
            ).referenceId;
            if (!references.add(id)) {
              throw StateError('Duplicate retirement reference');
            }
          }
          return _retireValidatedWorkspaceCaptures(selected, checkCurrent);
        }),
        checkCurrent,
      ),
    );
  }

  Future<List<PrivateFileLogicalRetirement>> _retireValidatedWorkspaceCaptures(
    List<PrivateWorkspaceRetirementCapture> selected,
    void Function()? checkCurrent,
  ) async {
    final logical = <PrivateFileLogicalRetirement>[];
    final targets = <(String, int), PrivateFileBinding>{};
    for (final captured in selected) {
      final result = await _retireWorkspaceReference(captured, checkCurrent);
      logical.add(result);
      targets[(result.binding.objectId, result.binding.revision)] =
          result.binding;
    }
    final pending = <(String, int)>{};
    // One scalar global-alias probe per unique target per128-row transaction,
    // rather than a growing scan for every alias in a10k same-object group.
    for (final target in targets.values) {
      final changed = await _workspaceStep(
        () => _update(
          "UPDATE private_file_objects SET state='deletePending',updated_at=unixepoch() "
          "WHERE owner_namespace=? AND object_id=? AND revision=? AND logical_length=? AND state='live' "
          'AND NOT EXISTS(SELECT 1 FROM private_file_references r WHERE r.owner_namespace=? AND r.object_id=? AND r.revision=?)',
          [
            owner.namespace,
            target.objectId,
            target.revision,
            target.logicalLength,
            owner.namespace,
            target.objectId,
            target.revision,
          ],
        ),
        checkCurrent,
      );
      if (changed == 1) {
        pending.add((target.objectId, target.revision));
      }
    }
    return List<PrivateFileLogicalRetirement>.unmodifiable([
      for (final value in logical)
        PrivateFileLogicalRetirement._(
          value.referenceId,
          value.referenceVersion,
          value.binding,
          pending.contains((value.binding.objectId, value.binding.revision)),
        ),
    ]);
  }

  Future<void> _assertRetirementMutation(
    PrivateWorkspaceRetirementCapture capture,
    void Function()? check,
  ) async {
    if (capture._mutation == null) return;
    final rows = await _workspaceStep(
      () => _rows('SELECT pending_sync FROM workspace_files WHERE id=?', [
        capture._read._tuple[0],
      ]),
      check,
    );
    if (rows.length != 1 ||
        rows.single.read<int>('pending_sync') != capture._mutation.pending) {
      throw StateError('Retirement sync acknowledgement changed');
    }
  }

  Future<PrivateFileLogicalRetirement> _retireWorkspaceReference(
    PrivateWorkspaceRetirementCapture captured,
    void Function()? checkCurrent,
  ) async {
    final read = captured._read;
    final history = read._selection.historicalRevision != null;
    final id = PrivateFileLocator.parse(read._tuple[14] as String).referenceId;
    final kind = history
        ? PrivateFileLegacyFeature.workspaceRevision
        : PrivateFileLegacyFeature.workspaceHead;
    final entity = read._tuple[12] as int;
    // The owning transaction rechecked every capture before the first change.
    // Reuse that fixed tuple rather than making three redundant per-alias reads.
    // Exact feature/reference CAS below still owns the actual mutation result.
    final f = <Object?>[
      read._tuple[14],
      read._tuple[15],
      read._tuple[16],
      history ? 0 : read._tuple[8],
      read._tuple[13],
      0,
    ];
    final r = read._tuple.sublist(20, 26);
    final o = read._tuple.sublist(26, 35);
    final original = _PublicationData.decode(
      _PublicationData(id, kind, entity, f, r, o, null).encode(),
    );
    final mutation = captured._mutation;
    final nextVersion = (f[3] as int) + (mutation?.pending == 1 ? 0 : 1);
    final changed = await _workspaceStep(
      () => history
          ? _update(
              'DELETE FROM workspace_file_revisions WHERE id=? AND file_id=? AND revision_number=? AND storage_path=? AND size_bytes=? AND content_hash IS ?',
              [entity, read._tuple[0], f[4], f[0], f[1], f[2]],
            )
          : mutation == null
          ? _update(
              'UPDATE workspace_files SET is_deleted=1,local_revision=local_revision+1,updated_at=unixepoch() '
              'WHERE id=? AND file_uuid=? AND storage_path=? AND size_bytes=? AND content_hash IS ? '
              'AND local_revision=? AND current_revision=? AND is_deleted=0',
              [entity, read._tuple[1], f[0], f[1], f[2], f[3], f[4]],
            )
          : _update(
              "UPDATE workspace_files SET is_deleted=1,deleted_at=?,deleted_by=?,updated_at=?,"
              "local_revision=?,pending_sync=1,sync_disposition='eligible' "
              'WHERE id=? AND file_uuid=? AND storage_path=? AND size_bytes=? AND content_hash IS ? '
              'AND local_revision=? AND current_revision=? AND updated_at=? AND pending_sync=? AND is_deleted=0',
              [
                mutation.epoch,
                mutation.actor,
                mutation.epoch,
                nextVersion,
                entity,
                read._tuple[1],
                f[0],
                f[1],
                f[2],
                f[3],
                f[4],
                read._tuple[9],
                mutation.pending,
              ],
            ),
      checkCurrent,
    );
    if (changed != 1) {
      throw StateError('Retirement feature changed');
    }
    final version = (r[1] as int) + 1;
    final operation = _ReferenceRetirementReceipt.operationId(
      owner.namespace,
      id,
      version,
    );
    final receipt = _ReferenceRetirementReceipt.decode(
      _ReferenceRetirementReceipt(
        owner.namespace,
        operation,
        original,
        read._tuple.take(20).toList(),
        history ? null : [...f.take(3), nextVersion, f[4], 1],
        version,
        mutation,
      ).encode(),
      owner.namespace,
    );
    final references = await _workspaceStep(
      () => _update(
        "UPDATE private_file_references SET storage_kind='retired',legacy_locator=NULL,"
        'object_id=NULL,revision=NULL,source_fingerprint=?,reference_version=?,updated_at=unixepoch() '
        "WHERE owner_namespace=? AND reference_id=? AND owner_kind=? AND entity_id=? AND slot='bytes' "
        'AND storage_kind IS ? AND reference_version IS ? AND legacy_locator IS ? '
        'AND source_fingerprint IS ? AND object_id IS ? AND revision IS ?',
        [
          receipt.digest,
          version,
          owner.namespace,
          id,
          kind.name,
          entity.toString(),
          ...r,
        ],
      ),
      checkCurrent,
    );
    if (references != 1) {
      throw StateError('Retirement reference changed');
    }
    await _workspaceStep(
      () => _statement(
        'INSERT INTO private_file_operations(owner_namespace,operation_id,process_nonce,graph_generation,kind,phase,'
        'reference_id,expected_reference_version,source_fingerprint,expected_references_json,target_object_id,target_revision) '
        "VALUES(?,?,?,?,'referenceRetirement','done',?,?,?,?,?,?)",
        [
          owner.namespace,
          operation,
          owner.processNonce,
          owner.generation,
          id,
          version,
          receipt.digest,
          receipt.encode(),
          read.target.binding.objectId,
          read.target.binding.revision,
        ],
      ),
      checkCurrent,
    );
    final target = read.target.binding;
    return PrivateFileLogicalRetirement._(id, version, target, false);
  }

  /// Validates every retired witness using a bounded reference-PK cursor. A
  /// version stamp or recognized state alone never makes the partition ready.
  Future<void> validateRetiredReferences() => _run(() async {
    String? cursor;
    while (true) {
      final refs = await _rows(
        "SELECT * FROM private_file_references WHERE owner_namespace=? AND storage_kind='retired' "
        'AND (? IS NULL OR reference_id>?) ORDER BY reference_id LIMIT 128',
        [owner.namespace, cursor, cursor],
      );
      if (refs.isEmpty) {
        return;
      }
      for (final ref in refs) {
        await _validateRetiredReference(ref);
      }
      cursor = refs.last.read<String>('reference_id');
    }
  });

  Future<void> _validateRetiredReference(QueryRow ref) async {
    final id = PrivateFileLocator.fromReferenceId(
      ref.read<String>('reference_id'),
    ).referenceId;
    final version = ref.read<int>('reference_version');
    final operation = _ReferenceRetirementReceipt.operationId(
      owner.namespace,
      id,
      version,
    );
    final rows = await _rows(
      'SELECT * FROM private_file_operations WHERE owner_namespace=? AND operation_id=? '
      'AND length(expected_references_json)<=8192 AND length(CAST(expected_references_json AS BLOB))<=8192',
      [owner.namespace, operation],
    );
    if (rows.length != 1) {
      throw StateError('Retired reference receipt missing');
    }
    final row = rows.single;
    final receipt = _ReferenceRetirementReceipt.decode(
      row.read<String>('expected_references_json'),
      owner.namespace,
    );
    if (row.read<String>('kind') != 'referenceRetirement' ||
        row.read<String>('phase') != 'done' ||
        row.readNullable<String>('reference_id') != id ||
        row.readNullable<int>('expected_reference_version') != version ||
        receipt.referenceVersion != version ||
        ref.read<String>('owner_kind') != receipt.original.kind.name ||
        ref.read<String>('entity_id') != receipt.original.entityId.toString() ||
        ref.read<String>('slot') != 'bytes' ||
        ref.readNullable<String>('legacy_locator') != null ||
        ref.readNullable<String>('object_id') != null ||
        ref.readNullable<int>('revision') != null ||
        ref.readNullable<String>('source_fingerprint') != receipt.digest ||
        row.readNullable<String>('source_fingerprint') != receipt.digest ||
        row.readNullable<String>('source_locator') != null ||
        row.read<String>('target_object_id') != receipt.original.object![0] ||
        row.read<int>('target_revision') != receipt.original.object![1]) {
      throw StateError('Retired reference witness disagrees');
    }
    final original = receipt.original;
    final features = await _rows('${original.spec.projection} WHERE id=?', [
      original.entityId,
    ]);
    if (receipt.postFeature == null) {
      if (features.isNotEmpty) {
        throw StateError('Retired history row reappeared');
      }
    } else {
      final feature = await _featureValues(original.spec, original.entityId);
      final head = await _rows(
        'SELECT file_uuid,scope,project_id,conversation_id,path FROM workspace_files WHERE id=?',
        [original.entityId],
      );
      if (jsonEncode(feature) != jsonEncode(receipt.postFeature) ||
          head.length != 1 ||
          jsonEncode([
                for (final key in [
                  'file_uuid',
                  'scope',
                  'project_id',
                  'conversation_id',
                  'path',
                ])
                  head.single.data[key],
              ]) !=
              jsonEncode(receipt.workspace.sublist(1, 6))) {
        throw StateError('Retired feature witness changed');
      }
    }
    if (receipt.mutation != null) {
      final rows = await _rows(
        'SELECT deleted_at,deleted_by,updated_at FROM workspace_files WHERE id=?',
        [original.entityId],
      );
      final mutation = receipt.mutation!;
      if (rows.length != 1 ||
          rows.single.readNullable<int>('deleted_at') != mutation.epoch ||
          rows.single.readNullable<String>('deleted_by') != mutation.actor ||
          rows.single.read<int>('updated_at') != mutation.epoch) {
        throw StateError('Retirement mutation witness changed');
      }
    }
    final objects = await _rows(
      'SELECT * FROM private_file_objects WHERE owner_namespace=? AND object_id=? AND revision=?',
      [owner.namespace, original.object![0], original.object![1]],
    );
    if (objects.length != 1) {
      throw StateError('Retired original object missing');
    }
    final object = objects.single;
    if (jsonEncode([
              object.read<int>('logical_length'),
              object.readNullable<String>('logical_sha256'),
              object.readNullable<String>('ciphertext_sha256'),
              object.readNullable<int>('ciphertext_length'),
              object.read<int>('format_version'),
              object.read<int>('key_id'),
            ]) !=
            jsonEncode(original.object!.sublist(2, 8)) ||
        !const [
          'live',
          'deletePending',
          'deleted',
        ].contains(object.read<String>('state'))) {
      throw StateError('Retired immutable object witness changed');
    }
  }
}

/// Original scoped head and scalar history watermark, not a hydrated ID list.
/// Pages cannot select newly inserted revisions above the original watermark.
final class PrivateWorkspaceHistoryRetirementCursor {
  PrivateWorkspaceHistoryRetirementCursor._(
    this._manifest,
    this._head,
    this._watermark,
    this._cutoff,
  );
  final PrivateFileManifest _manifest;
  final PrivateWorkspaceReadCapture _head;
  final int _watermark;
  final int _cutoff;
  int _last = 0;
  bool _busy = false;
  bool _complete = false;
}

/// Logical page result, separate from actual ciphertext settlement.
final class PrivateWorkspaceHistoryRetirementPage {
  PrivateWorkspaceHistoryRetirementPage._(this.retired, this.complete);
  final List<PrivateFileLogicalRetirement> retired;
  final bool complete;
}

extension PrivateWorkspaceHistoryRetirements on PrivateFileManifest {
  /// Captures the original head fence and scalar immutable history watermark.
  Future<PrivateWorkspaceHistoryRetirementCursor>
  captureWorkspaceHistoryRetirement(
    PrivateWorkspaceReadSelection current, {
    required int keepLast,
    void Function()? checkCurrent,
  }) => _run(
    () => _workspaceStep(
      () => _transaction(() async {
        if (keepLast < 1 || current.historicalRevision != null) {
          throw const PrivateFileException(
            AppErrorCode.privateFileBindingInvalid,
          );
        }
        final head = await _captureWorkspaceRead(current, checkCurrent);
        final rows = await _workspaceStep(
          () => _rows(
            'SELECT COALESCE(MAX(id),0) watermark FROM workspace_file_revisions WHERE file_id=?',
            [head._tuple[0]],
          ),
          checkCurrent,
        );
        return PrivateWorkspaceHistoryRetirementCursor._(
          this,
          head,
          rows.single.read<int>('watermark'),
          head.metadata.currentRevision - keepLast,
        );
      }),
      checkCurrent,
    ),
  );

  /// Exact original graph/CAS per128 primary keys. History removal and terminal
  /// reference receipts share the owning transaction; a new head loses the
  /// original fence rather than changing the selected revision mid-request.
  Future<PrivateWorkspaceHistoryRetirementPage> retireWorkspaceHistoryPage(
    PrivateWorkspaceHistoryRetirementCursor cursor, {
    void Function()? checkCurrent,
  }) async {
    if (!identical(cursor._manifest, this) || cursor._busy) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    cursor._busy = true;
    try {
      if (cursor._complete) {
        owner.requirePublicationAdmission();
        checkCurrent?.call();
        return PrivateWorkspaceHistoryRetirementPage._(const [], true);
      }
      int last = cursor._last;
      final result = await _run(
        () => _workspaceStep(
          () => _transaction(() async {
            await _assertWorkspaceReadCapture(cursor._head, checkCurrent);
            final rows = await _workspaceStep(
              () => _rows(
                'SELECT id,revision_number FROM workspace_file_revisions WHERE file_id=? AND id>? AND id<=? '
                'AND revision_number<=? ORDER BY id LIMIT 128',
                [
                  cursor._head._tuple[0],
                  cursor._last,
                  cursor._watermark,
                  cursor._cutoff,
                ],
              ),
              checkCurrent,
            );
            final captures = <PrivateWorkspaceRetirementCapture>[];
            final selection = cursor._head._selection;
            for (final row in rows) {
              captures.add(
                PrivateWorkspaceRetirementCapture._(
                  await _captureWorkspaceRead(
                    PrivateWorkspaceReadSelection(
                      scope: selection.scope,
                      scopeId: selection.scopeId,
                      path: selection.path,
                      expectedFileUuid: cursor._head.metadata.fileUuid,
                      expectedCurrentRevision:
                          cursor._head.metadata.currentRevision,
                      historicalRevision: row.read<int>('revision_number'),
                    ),
                    checkCurrent,
                  ),
                ),
              );
            }
            final retired = captures.isEmpty
                ? <PrivateFileLogicalRetirement>[]
                : await _retireValidatedWorkspaceCaptures(
                    captures,
                    checkCurrent,
                  );
            if (rows.isNotEmpty) {
              last = rows.last.read<int>('id');
            }
            return PrivateWorkspaceHistoryRetirementPage._(
              List.unmodifiable(retired),
              rows.length < 128,
            );
          }),
          checkCurrent,
        ),
      );
      // Cursor publication follows actual transaction acknowledgement. An
      // unknown commit cannot advance this receipt or assert physical cleanup.
      cursor._last = last;
      cursor._complete = result.complete;
      return result;
    } finally {
      cursor._busy = false;
    }
  }
}

// A tombstone can grant deletion of its immutable history, never a byte read.
// Constructor and complete selected head tuple stay inside this library.
final class _WorkspaceDeletedHistoryAdmission {
  _WorkspaceDeletedHistoryAdmission._(
    this.manifest,
    this.generation,
    this.head,
  );
  final PrivateFileManifest manifest;
  final int generation;
  final List<Object?> head;
}

/// Opaque original history-operation selection. It grants only examination of
/// its durable logical receipts, never a path or an arbitrary object binding.
final class PrivateWorkspaceHistoryRetirement {
  PrivateWorkspaceHistoryRetirement._(
    this._manifest,
    this._generation,
    this._head,
    this._watermark,
    this._keepRevision,
    this.retiredCount,
  );
  final PrivateFileManifest _manifest;
  final int _generation;
  final List<Object?> _head;
  final int _watermark;
  final int? _keepRevision;

  /// Actual logical rows removed in the acknowledged owning transaction.
  final int retiredCount;
}

extension PrivateWorkspaceFeatureRetirement on PrivateFileManifest {
  static const _deletedHeadProjection =
      'id,file_uuid,scope,project_id,conversation_id,path,storage_path,size_bytes,'
      'content_hash,current_revision,local_revision,updated_at,is_deleted';

  Future<void> _assertDeletedHistoryAdmission(
    _WorkspaceDeletedHistoryAdmission admission,
    void Function()? check,
  ) async {
    if (!identical(admission.manifest, this) ||
        admission.generation != owner.generation) {
      throw StateError('Deleted history owner changed');
    }
    final rows = await _workspaceStep(
      () => _rows(
        'SELECT $_deletedHeadProjection FROM workspace_files WHERE id=?',
        [admission.head[0]],
      ),
      check,
    );
    if (rows.length != 1 ||
        jsonEncode(rows.single.data.values.toList()) !=
            jsonEncode(admission.head)) {
      throw StateError('Deleted history head changed');
    }
  }

  Future<_WorkspaceDeletedHistoryAdmission> _captureDeletedHistoryAdmission(
    QueryRow head,
    void Function()? check,
  ) async {
    final id = PrivateFileLocator.parse(
      head.read<String>('storage_path'),
    ).referenceId;
    final refs = await _workspaceStep(
      () => _rows(
        "SELECT * FROM private_file_references WHERE owner_namespace=? AND reference_id=? AND storage_kind='retired'",
        [owner.namespace, id],
      ),
      check,
    );
    if (refs.length != 1) throw StateError('Deleted history receipt missing');
    await _workspaceStep(() => _validateRetiredReference(refs.single), check);
    if (refs.single.read<String>('owner_kind') !=
            PrivateFileLegacyFeature.workspaceHead.name ||
        refs.single.read<String>('entity_id') !=
            head.read<int>('id').toString()) {
      throw StateError('Deleted history receipt belongs to another head');
    }
    return _WorkspaceDeletedHistoryAdmission._(
      this,
      owner.generation,
      List<Object?>.unmodifiable(head.data.values),
    );
  }

  /// Static scoped deletion-only selection, with a scalar PK watermark and
  /// bounded128-row pages. Live read admission is unchanged.
  Future<int> forgetWorkspaceHistory(
    PrivateWorkspaceReadSelection selection,
    void Function()? check,
  ) async =>
      (await retireWorkspaceHistory(selection, check))?.retiredCount ?? 0;

  /// Returns only an engine-minted original operation selection after the actual
  /// logical transaction joins. Physical completion uses these exact receipts.
  Future<PrivateWorkspaceHistoryRetirement?> retireWorkspaceHistory(
    PrivateWorkspaceReadSelection selection,
    void Function()? check,
  ) => _run(
    () => _workspaceStep(
      () => _transaction(() async {
        if (selection.historicalRevision != null) {
          throw const PrivateFileException(
            AppErrorCode.privateFileBindingInvalid,
          );
        }
        final heads = await _workspaceStep(
          () => _rows(
            'SELECT $_deletedHeadProjection FROM workspace_files WHERE scope=? AND project_id IS ? '
            'AND conversation_id IS ? AND path=? AND (? IS NULL OR file_uuid=?) LIMIT 2',
            [
              selection.scope.name,
              selection.scope == PrivateWorkspaceScope.project
                  ? selection.scopeId
                  : null,
              selection.scope == PrivateWorkspaceScope.chat
                  ? selection.scopeId
                  : null,
              selection.path,
              selection.expectedFileUuid,
              selection.expectedFileUuid,
            ],
          ),
          check,
        );
        if (heads.isEmpty) return null;
        if (heads.length != 1) throw StateError('Workspace head is ambiguous');
        final head = heads.single;
        final uuid = head.read<String>('file_uuid');
        final revision = head.read<int>('current_revision');
        if ((selection.expectedFileUuid != null &&
                selection.expectedFileUuid != uuid) ||
            (selection.expectedCurrentRevision != null &&
                selection.expectedCurrentRevision != revision)) {
          throw StateError('Workspace history head changed');
        }
        final deleted = head.read<int>('is_deleted') == 1;
        final admission = deleted
            ? await _captureDeletedHistoryAdmission(head, check)
            : null;
        final current = deleted
            ? null
            : await _captureWorkspaceRead(selection, check);
        final bounds = await _workspaceStep(
          () => _rows(
            'SELECT COALESCE(MAX(id),0) watermark,COALESCE(MAX(revision_number),0) latest '
            'FROM workspace_file_revisions WHERE file_id=?',
            [head.read<int>('id')],
          ),
          check,
        );
        if (bounds.single.read<int>('latest') > revision) {
          throw StateError('Workspace history is ahead of captured head');
        }
        final watermark = bounds.single.read<int>('watermark');
        var cursor = 0;
        var removed = 0;
        while (true) {
          if (admission != null) {
            await _assertDeletedHistoryAdmission(admission, check);
          } else {
            await _assertWorkspaceReadCapture(current!, check);
          }
          final rows = await _workspaceStep(
            () => _rows(
              'SELECT id,revision_number FROM workspace_file_revisions WHERE file_id=? AND id>? AND id<=? '
              '${deleted ? "" : "AND revision_number<>? "}ORDER BY id LIMIT 128',
              [head.read<int>('id'), cursor, watermark, if (!deleted) revision],
            ),
            check,
          );
          final captures = <PrivateWorkspaceRetirementCapture>[];
          for (final row in rows) {
            captures.add(
              PrivateWorkspaceRetirementCapture._(
                await _captureWorkspaceRead(
                  PrivateWorkspaceReadSelection(
                    scope: selection.scope,
                    scopeId: selection.scopeId,
                    path: selection.path,
                    expectedFileUuid: uuid,
                    expectedCurrentRevision: revision,
                    historicalRevision: row.read<int>('revision_number'),
                  ),
                  check,
                  deletedHistory: admission,
                ),
              ),
            );
          }
          if (captures.isNotEmpty) {
            await _retireValidatedWorkspaceCaptures(captures, check);
            removed += captures.length;
            cursor = rows.last.read<int>('id');
          }
          if (rows.length < 128) break;
        }
        if (admission != null) {
          await _assertDeletedHistoryAdmission(admission, check);
          final count = await _workspaceStep(
            () => _update(
              'UPDATE workspace_files SET extracted_text=NULL WHERE id=? AND file_uuid=? '
              'AND current_revision=? AND local_revision=? AND storage_path=? AND is_deleted=1',
              [
                head.read<int>('id'),
                uuid,
                revision,
                head.read<int>('local_revision'),
                head.read<String>('storage_path'),
              ],
            ),
            check,
          );
          if (count != 1) {
            throw StateError('Deleted history head changed before blanking');
          }
        }
        return PrivateWorkspaceHistoryRetirement._(
          this,
          owner.generation,
          List<Object?>.unmodifiable(head.data.values),
          watermark,
          deleted ? null : revision,
          removed,
        );
      }),
      check,
    ),
  );

  /// Synchronous exact original library/generation seal. No path or SQL is
  /// touched for a foreign opaque selection.
  void requireHistoryRetirementBinding(
    PrivateWorkspaceHistoryRetirement selection,
  ) {
    owner.requirePublicationAdmission();
    if (!identical(selection._manifest, this) ||
        selection._generation != owner.generation) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  Future<void> _assertHistoryRetirementSelection(
    PrivateWorkspaceHistoryRetirement selection,
    void Function()? check,
  ) async {
    requireHistoryRetirementBinding(selection);
    final rows = await _workspaceStep(
      () => _rows(
        'SELECT $_deletedHeadProjection FROM workspace_files WHERE id=?',
        [selection._head[0]],
      ),
      check,
    );
    if (rows.length != 1 ||
        jsonEncode(rows.single.data.values.toList()) !=
            jsonEncode(selection._head)) {
      throw StateError('Original history cleanup head changed');
    }
  }

  String get _selectedRetirementReceipt =>
      "p.kind='referenceRetirement' AND p.phase='done' AND p.owner_namespace=o.owner_namespace "
      'AND p.target_object_id=o.object_id AND p.target_revision=o.revision '
      "AND json_extract(p.expected_references_json,'\$.workspace[0]')=? "
      "AND json_extract(p.expected_references_json,'\$.workspace[1]')=? "
      "AND json_extract(p.expected_references_json,'\$.workspace[2]')=? "
      "AND json_extract(p.expected_references_json,'\$.workspace[3]') IS ? "
      "AND json_extract(p.expected_references_json,'\$.workspace[4]') IS ? "
      "AND json_extract(p.expected_references_json,'\$.workspace[5]')=? "
      "AND ((json_extract(json_extract(p.expected_references_json,'\$.original'),'\$.kind')='workspaceRevision' "
      "AND json_extract(p.expected_references_json,'\$.workspace[12]')<=? "
      "AND json_extract(p.expected_references_json,'\$.workspace[13]') IS NOT ?) "
      "OR (? IS NULL AND json_extract(json_extract(p.expected_references_json,'\$.original'),'\$.kind')='workspaceHead' "
      "AND json_extract(p.expected_references_json,'\$.workspace[12]')=?))";

  List<Object?> _historyRetirementVariables(
    PrivateWorkspaceHistoryRetirement s,
  ) => [
    ...s._head.take(6),
    s._watermark,
    s._keepRevision,
    s._keepRevision,
    s._head[0],
  ];

  /// Bounded immutable-object pages, selected solely through genuine terminal
  /// logical receipts and exact original scope/UUID/head watermark.
  Future<List<PrivateFileBinding>> workspaceHistoryRetirementTargets(
    PrivateWorkspaceHistoryRetirement selection, {
    String? objectCursor,
    int? revisionCursor,
    void Function()? checkCurrent,
  }) => _run(
    () => _workspaceStep(() async {
      await _assertHistoryRetirementSelection(selection, checkCurrent);
      final rows = await _workspaceStep(
        () => _rows(
          "SELECT o.object_id,o.revision,o.logical_length FROM private_file_objects o WHERE o.owner_namespace=? "
          "AND o.state='deletePending' AND ( ? IS NULL OR o.object_id>? OR (o.object_id=? AND o.revision>?)) "
          'AND NOT EXISTS(SELECT 1 FROM private_file_references r WHERE r.owner_namespace=o.owner_namespace '
          'AND r.object_id=o.object_id AND r.revision=o.revision) '
          'AND EXISTS(SELECT 1 FROM private_file_operations p WHERE $_selectedRetirementReceipt) '
          'ORDER BY o.object_id,o.revision LIMIT 128',
          [
            owner.namespace,
            objectCursor,
            objectCursor,
            objectCursor,
            revisionCursor,
            ..._historyRetirementVariables(selection),
          ],
        ),
        checkCurrent,
      );
      return List<PrivateFileBinding>.unmodifiable([
        for (final row in rows)
          PrivateFileBinding(
            owner: owner.identity,
            objectId: row.read<String>('object_id'),
            revision: row.read<int>('revision'),
            logicalLength: row.read<int>('logical_length'),
          ),
      ]);
    }, checkCurrent),
  );

  /// Exact pending v4 slot membership; a foreign target is preserved rather than
  /// swept or waited on by this history operation.
  Future<bool> historyRetirementOwnsTarget(
    PrivateWorkspaceHistoryRetirement selection,
    PrivateFileBinding binding, {
    void Function()? checkCurrent,
  }) => _run(
    () => _workspaceStep(() async {
      await _assertHistoryRetirementSelection(selection, checkCurrent);
      if (binding.owner != owner.identity) return false;
      final rows = await _workspaceStep(
        () => _rows(
          'SELECT o.logical_length FROM private_file_objects o WHERE o.owner_namespace=? AND o.object_id=? AND o.revision=? '
          'AND EXISTS(SELECT 1 FROM private_file_operations p WHERE $_selectedRetirementReceipt)',
          [
            owner.namespace,
            binding.objectId,
            binding.revision,
            ..._historyRetirementVariables(selection),
          ],
        ),
        checkCurrent,
      );
      return rows.length == 1 &&
          rows.single.read<int>('logical_length') == binding.logicalLength;
    }, checkCurrent),
  );

  /// All selected heads are tombstoned in one owning SQL transaction. A count
  /// race refuses before the first mutation; every page is at most128 PKs.
  Future<int> retireWorkspaceDescendants({
    required PrivateWorkspaceScope scope,
    required int? scopeId,
    required String path,
    required PrivateWorkspaceDeletion mutation,
    int? expectedCount,
    void Function()? checkCurrent,
  }) => _run(
    () => _workspaceStep(
      () => _transaction(() async {
        // Reuse the strict scoped path grammar without allowing a root as a file.
        if (path.isNotEmpty) {
          PrivateWorkspaceReadSelection(
            scope: scope,
            scopeId: scopeId,
            path: path,
          );
        } else if ((scope == PrivateWorkspaceScope.home) != (scopeId == null) ||
            (scopeId != null && scopeId < 1)) {
          throw const PrivateFileException(
            AppErrorCode.privateFileBindingInvalid,
          );
        }
        final clauses = <String>[
          'scope=?',
          'project_id IS ?',
          'conversation_id IS ?',
          'is_deleted=0',
        ];
        final values = <Object?>[
          scope.name,
          scope == PrivateWorkspaceScope.project ? scopeId : null,
          scope == PrivateWorkspaceScope.chat ? scopeId : null,
        ];
        if (path.isNotEmpty) {
          clauses.add('(path>=? COLLATE BINARY AND path<? COLLATE BINARY)');
          values.addAll(['$path/', '${path}0']);
        }
        for (final hidden
            in scope == PrivateWorkspaceScope.chat
                ? ['.tool_results', '.images']
                : scope == PrivateWorkspaceScope.project
                ? ['.skills']
                : <String>[]) {
          if (path != hidden && !path.startsWith('$hidden/')) {
            clauses.add(
              'NOT (path=? OR (path>=? COLLATE BINARY AND path<? COLLATE BINARY))',
            );
            values.addAll([hidden, '$hidden/', '${hidden}0']);
          }
        }
        final where = clauses.join(' AND ');
        final bounds = await _workspaceStep(
          () => _rows(
            'SELECT COUNT(*) total,COALESCE(MAX(id),0) watermark FROM workspace_files WHERE $where',
            values,
          ),
          checkCurrent,
        );
        final count = bounds.single.read<int>('total');
        if (expectedCount != null && expectedCount != count) {
          throw StateError('Workspace descendant count changed');
        }
        final watermark = bounds.single.read<int>('watermark');
        var cursor = 0;
        var retired = 0;
        while (true) {
          final rows = await _workspaceStep(
            () => _rows(
              'SELECT id,path,file_uuid,current_revision FROM workspace_files WHERE $where AND id>? AND id<=? '
              'ORDER BY id LIMIT 128',
              [...values, cursor, watermark],
            ),
            checkCurrent,
          );
          final captures = <PrivateWorkspaceRetirementCapture>[];
          for (final row in rows) {
            captures.add(
              await captureWorkspaceRetirement(
                PrivateWorkspaceReadSelection(
                  scope: scope,
                  scopeId: scopeId,
                  path: row.read<String>('path'),
                  expectedFileUuid: row.read<String>('file_uuid'),
                  expectedCurrentRevision: row.read<int>('current_revision'),
                ),
                mutation: mutation,
                checkCurrent: checkCurrent,
              ),
            );
          }
          if (captures.isNotEmpty) {
            await retireWorkspaceReferences(
              captures,
              checkCurrent: checkCurrent,
            );
            retired += captures.length;
            cursor = rows.last.read<int>('id');
          }
          if (rows.length < 128) break;
        }
        if (retired != count) {
          throw StateError('Workspace descendant selection changed');
        }
        return retired;
      }),
      checkCurrent,
    ),
  );
}

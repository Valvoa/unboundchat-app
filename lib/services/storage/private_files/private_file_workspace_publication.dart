// SPDX-License-Identifier: MIT
part of 'private_file_manifest.dart';

List<Object?> _workspaceRequestValues(PrivateWorkspaceWrite r) => [
  r.scope.name,
  r.scopeId,
  r.fileUuid,
  r.path,
  r.mimeType,
  r.kind.name,
  r.actor.name,
  r.originRunId,
  r.requiresAbsent ? 1 : 0,
  r.expectedRevision,
  r.expectedFileUuid,
];

PrivateWorkspaceWrite _workspaceRequest(List<dynamic> v) {
  if (v.length != 11 ||
      v[0] is! String ||
      (v[1] != null && v[1] is! int) ||
      v[2] is! String ||
      v[3] is! String ||
      v[4] is! String ||
      v[5] is! String ||
      v[6] is! String ||
      (v[7] != null && v[7] is! int) ||
      !const [0, 1].contains(v[8]) ||
      (v[9] != null && v[9] is! int) ||
      (v[10] != null && v[10] is! String)) {
    throw const FormatException('Invalid workspace publication request');
  }
  return PrivateWorkspaceWrite(
    scope: PrivateWorkspaceScope.values.byName(v[0] as String),
    scopeId: v[1] as int?,
    fileUuid: v[2] as String,
    path: v[3] as String,
    mimeType: v[4] as String,
    kind: PrivateWorkspaceKind.values.byName(v[5] as String),
    actor: PrivateWorkspaceActor.values.byName(v[6] as String),
    originRunId: v[7] as int?,
    requiresAbsent: v[8] == 1,
    expectedRevision: v[9] as int?,
    expectedFileUuid: v[10] as String?,
  );
}

/// Fixed two-alias publication; no source text or arbitrary feature list is journaled.
final class _WorkspacePublicationData {
  const _WorkspacePublicationData(
    this.request,
    this.head,
    this.original,
    this.headReference,
    this.revisionReference,
    this.target,
    this.receipt, {
    this.formatVersion = 2,
  });
  final int formatVersion;
  final PrivateWorkspaceWrite request;
  final List<Object?>? head;
  final _PublicationData? original;
  final String headReference;
  final String revisionReference;
  final List<Object>? target;
  // Actual generated head PK, revision PK, revision, local version, head-ref version.
  final List<int>? receipt;
  String encode() => jsonEncode({
    'version': formatVersion,
    'request': _workspaceRequestValues(request),
    'head': head,
    'original': original == null ? null : jsonDecode(original!.encode()),
    'headReference': headReference,
    'revisionReference': revisionReference,
    'target': target,
    'receipt': receipt,
  });
  static _WorkspacePublicationData decode(String raw) {
    if (utf8.encode(raw).length > 8192) {
      throw const FormatException('Workspace publication tuple too large');
    }
    final d = jsonDecode(raw);
    if (d is! Map<String, dynamic> ||
        d.length != 8 ||
        !d.keys.toSet().containsAll(const [
          'version',
          'request',
          'head',
          'original',
          'headReference',
          'revisionReference',
          'target',
          'receipt',
        ]) ||
        !const [1, 2].contains(d['version']) ||
        d['request'] is! List ||
        d['headReference'] is! String ||
        d['revisionReference'] is! String) {
      throw const FormatException('Invalid workspace publication tuple');
    }
    final request = _workspaceRequest(d['request'] as List);
    final hr = PrivateFileLocator.fromReferenceId(
      d['headReference'] as String,
    ).referenceId;
    final rr = PrivateFileLocator.fromReferenceId(
      d['revisionReference'] as String,
    ).referenceId;
    if (hr == rr) {
      throw const FormatException('Workspace references must be distinct');
    }
    final h = d['head'];
    if ((request.requiresAbsent && h != null) ||
        (request.expectedRevision != null &&
            (h is! List ||
                h.length < 10 ||
                h[9] != request.expectedRevision)) ||
        (request.expectedFileUuid != null &&
            (h is! List || h.length < 2 || h[1] != request.expectedFileUuid))) {
      throw const FormatException('Workspace request expectation disagrees');
    }
    final old = d['original'] == null
        ? null
        : _PublicationData.decode(jsonEncode(d['original']));
    if ((h == null) != (old == null)) {
      throw const FormatException('Workspace original head missing');
    }
    if (h != null) {
      if (h is! List ||
          h.length != (d['version'] == 1 ? 15 : 16) ||
          (d['version'] == 2 && !const [0, 1].contains(h[15])) ||
          h[0] is! int ||
          (h[0] as int) < 1 ||
          h[1] != request.fileUuid ||
          h[2] != request.scope.name ||
          h[3] !=
              (request.scope == PrivateWorkspaceScope.project
                  ? request.scopeId
                  : null) ||
          h[4] !=
              (request.scope == PrivateWorkspaceScope.chat
                  ? request.scopeId
                  : null) ||
          h[5] != request.path ||
          h[6] is! String ||
          h[7] is! int ||
          (h[7] as int) < 0 ||
          (h[8] != null && h[8] is! String) ||
          h[9] is! int ||
          (h[9] as int) < 1 ||
          h[10] is! int ||
          (h[10] as int) < 0 ||
          h[11] != 0 ||
          h[12] != null ||
          h[13] != null ||
          h[14] is! int ||
          old!.kind != PrivateFileLegacyFeature.workspaceHead ||
          old.entityId != h[0] ||
          old.referenceId != hr ||
          old.desired != null ||
          old.target != null ||
          jsonEncode(old.feature) !=
              jsonEncode([h[6], h[7], h[8], h[10], h[9], h[11]])) {
        throw const FormatException('Workspace original tuple disagrees');
      }
    }
    final target = d['target'];
    if (target != null) {
      if (target is! List ||
          target.length != 3 ||
          target[0] is! String ||
          target[1] is! int ||
          (target[1] as int) < 0 ||
          target[2] is! int ||
          (target[2] as int) < 0 ||
          (target[2] as int) > 25 * 1024 * 1024) {
        throw const FormatException('Invalid workspace immutable target');
      }
      PrivateFileLocator.fromReferenceId(target[0] as String);
    }
    final receipt = d['receipt'];
    if (receipt != null &&
        (receipt is! List ||
            receipt.length != 5 ||
            target == null ||
            receipt.any((v) => v is! int || v < 0) ||
            receipt[0] < 1 ||
            receipt[1] < 1 ||
            receipt[2] != (h == null ? 1 : (h[9] as int) + 1) ||
            receipt[3] !=
                (h == null
                    ? 0
                    : (h[10] as int) +
                          (d['version'] == 2 && h[15] == 1 ? 0 : 1)) ||
            receipt[4] !=
                (old?.reference == null
                    ? 0
                    : (old!.reference![1] as int) + 1) ||
            (h != null && receipt[0] != h[0]))) {
      throw const FormatException('Invalid workspace committed receipt');
    }
    return _WorkspacePublicationData(
      request,
      h == null ? null : List<Object?>.from(h as List),
      old,
      hr,
      rr,
      target == null ? null : List<Object>.from(target as List),
      receipt == null ? null : List<int>.from(receipt as List),
      formatVersion: d['version'] as int,
    );
  }
}

final class _CapturedWorkspace
    implements PrivateWorkspacePublicationExpectation {
  const _CapturedWorkspace(this.manifest, this.generation, this.data);
  final PrivateFileManifest manifest;
  final int generation;
  final _WorkspacePublicationData data;
  @override
  String get headLocator =>
      PrivateFileLocator.fromReferenceId(data.headReference).value;
  @override
  String get revisionLocator =>
      PrivateFileLocator.fromReferenceId(data.revisionReference).value;
}

/// Static workspace transactions in the existing SQLCipher manifest owner.
extension PrivateWorkspacePublication on PrivateFileManifest {
  Future<T> _workspaceStep<T>(
    Future<T> Function() work,
    void Function()? check,
  ) async {
    check?.call();
    _requirePublicationOwner();
    final value = await work();
    _requirePublicationOwner();
    check?.call();
    return value;
  }

  Future<List<Object?>?> _workspaceHead(PrivateWorkspaceWrite r) async {
    final rows = await _rows(
      'SELECT id,file_uuid,scope,project_id,conversation_id,path,storage_path,'
      'size_bytes,content_hash,current_revision,local_revision,is_deleted,legacy_project_file_id,'
      'legacy_agent_workspace_file_id,updated_at,pending_sync FROM workspace_files '
      'WHERE scope=? AND project_id IS ? AND conversation_id IS ? AND path=? AND is_deleted=0 LIMIT 2',
      [
        r.scope.name,
        r.scope == PrivateWorkspaceScope.project ? r.scopeId : null,
        r.scope == PrivateWorkspaceScope.chat ? r.scopeId : null,
        r.path,
      ],
    );
    if (rows.length > 1) {
      throw StateError('Workspace logical key ambiguous');
    }
    if (rows.isEmpty) {
      return null;
    }
    final f = rows.single;
    return [
      f.read<int>('id'),
      f.read<String>('file_uuid'),
      f.read<String>('scope'),
      f.readNullable<int>('project_id'),
      f.readNullable<int>('conversation_id'),
      f.read<String>('path'),
      f.read<String>('storage_path'),
      f.read<int>('size_bytes'),
      f.readNullable<String>('content_hash'),
      f.read<int>('current_revision'),
      f.read<int>('local_revision'),
      f.read<int>('is_deleted'),
      f.readNullable<int>('legacy_project_file_id'),
      f.readNullable<int>('legacy_agent_workspace_file_id'),
      f.read<int>('updated_at'),
      f.read<int>('pending_sync'),
    ];
  }

  /// Captures the original logical key, feature tuple and immutable alias authority.
  Future<PrivateWorkspacePublicationExpectation> captureWorkspaceWrite(
    PrivateWorkspaceWrite request,
    String proposedHead,
    String revisionRef,
  ) => _run(
    () => _publicationStep(
      () => _transaction(() async {
        final h = await _publicationStep(() => _workspaceHead(request));
        if ((request.requiresAbsent && h != null) ||
            (request.expectedRevision != null &&
                request.expectedRevision != h?[9]) ||
            (request.expectedFileUuid != null &&
                request.expectedFileUuid != h?[1]) ||
            (h != null &&
                (h[1] != request.fileUuid || h[12] != null || h[13] != null))) {
          throw StateError('Workspace expectation changed');
        }
        var headRef = proposedHead;
        _PublicationData? original;
        if (h != null) {
          final aliases = await _publicationStep(
            () => _rows(
              'SELECT reference_id FROM private_file_references '
              "WHERE owner_namespace=? AND owner_kind='workspaceHead' AND entity_id=? AND slot='bytes' LIMIT 2",
              [owner.namespace, (h[0] as int).toString()],
            ),
          );
          if (aliases.length > 1) {
            throw StateError('Workspace head reference ambiguous');
          }
          if (aliases.isNotEmpty) {
            headRef = aliases.single.read<String>('reference_id');
          }
          final f = [h[6], h[7], h[8], h[10], h[9], h[11]];
          final spec = _legacyFeatures.singleWhere(
            (s) => s.kind == PrivateFileLegacyFeature.workspaceHead,
          );
          final ref = await _publicationStep(
            () => _referenceValues(headRef, spec, h[0] as int, fresh: true),
          );
          final object = await _publicationStep(
            () => _objectValues(ref, fresh: true),
          );
          original = _PublicationData.decode(
            _PublicationData(
              headRef,
              spec.kind,
              h[0] as int,
              f,
              ref,
              object,
              null,
            ).encode(),
          );
        }
        final data = _WorkspacePublicationData.decode(
          _WorkspacePublicationData(
            request,
            h,
            original,
            headRef,
            revisionRef,
            null,
            null,
          ).encode(),
        );
        return _CapturedWorkspace(this, owner.generation, data);
      }),
    ),
  );

  Future<void> _assertWorkspaceOriginal(
    _WorkspacePublicationData d,
    void Function()? check,
  ) async {
    final current = await _workspaceStep(
      () => _workspaceHead(d.request),
      check,
    );
    final compared = d.formatVersion == 1 && current != null
        ? current.take(15).toList()
        : current;
    if (jsonEncode(compared) != jsonEncode(d.head)) {
      throw StateError('Workspace original head changed');
    }
    if (d.original case final old?) {
      await _workspaceStep(
        () => _assertOriginalPublication(old, fresh: true, check: check),
        check,
      );
    } else {
      final refs = await _workspaceStep(
        () => _rows(
          'SELECT reference_id FROM private_file_references '
          'WHERE owner_namespace=? AND reference_id IN (?,?) LIMIT 1',
          [owner.namespace, d.headReference, d.revisionReference],
        ),
        check,
      );
      if (refs.isNotEmpty) {
        throw StateError('Workspace new reference collision');
      }
    }
    final revisionCollision = await _workspaceStep(
      () => _rows(
        'SELECT reference_id FROM private_file_references '
        'WHERE owner_namespace=? AND reference_id=? LIMIT 1',
        [owner.namespace, d.revisionReference],
      ),
      check,
    );
    if (revisionCollision.isNotEmpty) {
      throw StateError('Workspace revision reference collision');
    }
  }

  _WorkspacePublicationData _workspaceData(QueryRow op) {
    final d = _WorkspacePublicationData.decode(
      op.read<String>('expected_references_json'),
    );
    // Before commit the version names the original reference; the committed
    // receipt names the actual inserted/CAS reference version in the same TX.
    if (op.read<String>('kind') != 'preparedWorkspacePublication' ||
        d.target == null ||
        op.read<String>('target_object_id') != d.target![0] ||
        op.read<int>('target_revision') != d.target![1] ||
        op.readNullable<String>('source_locator') != null ||
        op.readNullable<String>('source_fingerprint') != null ||
        op.readNullable<String>('reference_id') !=
            (d.receipt != null || d.original?.reference != null
                ? d.headReference
                : null) ||
        op.readNullable<int>('expected_reference_version') !=
            (d.receipt == null ? (d.original?.reference?[1]) : d.receipt![4]) ||
        (const [
              'committed',
              'deletePending',
              'done',
            ].contains(op.read<String>('phase')) !=
            (d.receipt != null))) {
      throw StateError('Workspace publication journal disagrees');
    }
    return d;
  }

  void _validatePreparedJournal(QueryRow op) {
    if (op.read<String>('kind') == 'preparedPublication') {
      _publicationData(op);
    } else if (op.read<String>('kind') == 'preparedWorkspacePublication') {
      _workspaceData(op);
    } else {
      throw StateError('Unknown prepared publication kind');
    }
  }

  /// Classifies the actual journal without granting publication authority.
  Future<bool> isWorkspacePublication(String id) => _run(
    () async =>
        (await _operation(id)).read<String>('kind') ==
        'preparedWorkspacePublication',
  );

  /// Persists a strict v3 bootstrap and bounded original tuple before native bytes.
  Future<void> planWorkspacePublication(
    String id,
    PrivateFileBinding binding,
    PrivateWorkspacePublicationExpectation expectation,
    void Function()? check,
  ) => _run(() async {
    if (expectation is! _CapturedWorkspace ||
        !identical(expectation.manifest, this) ||
        expectation.generation != owner.generation ||
        binding.owner != owner.identity ||
        binding.logicalLength > 25 * 1024 * 1024) {
      throw StateError('Workspace captured owner changed');
    }
    final original = expectation.data;
    final d = _WorkspacePublicationData.decode(
      _WorkspacePublicationData(
        original.request,
        original.head,
        original.original,
        original.headReference,
        original.revisionReference,
        [binding.objectId, binding.revision, binding.logicalLength],
        null,
        formatVersion: original.formatVersion,
      ).encode(),
    );
    _id(id);
    if (await _workspaceStep(hasUnsettledPrivateWork, check)) {
      throw StateError('Private file recovery required');
    }
    await _workspaceStep(
      () => _writeBootstrap(
        jsonEncode({'version': 3, 'owner': owner.namespace, 'operation': id}),
      ),
      check,
    );
    await _workspaceStep(
      () => _transaction(() async {
        await _assertWorkspaceOriginal(d, check);
        await _workspaceStep(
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
          check,
        );
        await _workspaceStep(
          () => _statement(
            'INSERT INTO private_file_operations '
            '(owner_namespace,operation_id,process_nonce,graph_generation,kind,reference_id,expected_reference_version,'
            'expected_references_json,target_object_id,target_revision) VALUES (?,?,?,?,?,?,?,?,?,?)',
            [
              owner.namespace,
              id,
              owner.processNonce,
              owner.generation,
              'preparedWorkspacePublication',
              d.original?.reference == null ? null : d.headReference,
              d.original?.reference?[1],
              d.encode(),
              binding.objectId,
              binding.revision,
            ],
          ),
          check,
        );
      }),
      check,
    );
  });

  Future<PrivateFileTarget> _workspaceTarget(
    QueryRow op,
    _WorkspacePublicationData d, {
    bool fresh = false,
    void Function()? check,
  }) async {
    final target = fresh
        ? await _workspaceStep(
            () => pendingTarget(op.read<String>('operation_id')),
            check,
          )
        : await pendingTarget(op.read<String>('operation_id'));
    if (jsonEncode([
              target.binding.objectId,
              target.binding.revision,
              target.binding.logicalLength,
            ]) !=
            jsonEncode(d.target) ||
        target.formatVersion != 1 ||
        target.keyId != 1) {
      throw StateError('Workspace immutable target changed');
    }
    return target;
  }

  /// Atomically publishes the head, immutable revision, two aliases and commit proof.
  Future<PrivateWorkspacePublicationReceipt> commitWorkspacePublication(
    String id,
    String? authoredText,
    void Function()? check,
  ) => _run(() async {
    check?.call();
    _requirePublicationOwner();
    // Admission inside the transaction can still roll back. After its actual
    // return the publisher must retain the receipt before checking admission.
    return _transaction(() async {
      final op = await _workspaceStep(() => _operation(id), check);
      final d = _workspaceData(op);
      if (op.read<String>('phase') != 'verified' ||
          d.receipt != null ||
          owner.hasRetainedNativeHandles) {
        throw StateError('Workspace publication unsettled');
      }
      await _assertWorkspaceOriginal(d, check);
      final target = await _workspaceStep(
        () => _workspaceTarget(op, d, fresh: true, check: check),
        check,
      );
      final proof = target.proof;
      if (proof == null) {
        throw StateError('Workspace proof unavailable');
      }
      if (authoredText != null) {
        final encoded = utf8.encode(authoredText);
        if (encoded.length > 25 * 1024 * 1024 ||
            encoded.length != target.binding.logicalLength ||
            crypto.sha256.convert(encoded).toString() != proof.logicalSha256) {
          throw const PrivateFileException(
            AppErrorCode.privateFileAuthenticationFailed,
          );
        }
      }
      final leases = await _workspaceStep(
        () => _rows(
          'SELECT lease_id FROM private_file_leases '
          "WHERE owner_namespace=? AND operation_id=? AND state!='closed' LIMIT 1",
          [owner.namespace, id],
        ),
        check,
      );
      if (leases.isNotEmpty) {
        throw StateError('Workspace producer unsettled');
      }
      final r = d.request;
      final parts = r.path.split('/');
      final ancestors = [
        for (var i = 1; i < parts.length; i++) parts.take(i).join('/'),
      ];
      final ancestorClause = ancestors.isEmpty
          ? ''
          : " OR path COLLATE BINARY IN (${List.filled(ancestors.length, '?').join(',')})";
      // Recheck in the actual publication transaction, after native work has
      // joined. Neither capture nor preparation reserves implicit directories.
      final conflicts = await _workspaceStep(
        () => _rows(
          'SELECT id FROM workspace_files WHERE scope=? AND project_id IS ? '
          'AND conversation_id IS ? AND is_deleted=0 '
          'AND ((path >= ? COLLATE BINARY AND path < ? COLLATE BINARY)'
          '$ancestorClause) LIMIT 1',
          [
            r.scope.name,
            r.scope == PrivateWorkspaceScope.project ? r.scopeId : null,
            r.scope == PrivateWorkspaceScope.chat ? r.scopeId : null,
            '${r.path}/',
            '${r.path}0',
            ...ancestors,
          ],
        ),
        check,
      );
      if (conflicts.isNotEmpty) {
        // The prepared publication owner logs the refusal and joins rollback.
        throw const PrivateFileException(
          AppErrorCode.workspaceRevisionConflict,
        );
      }
      final revision = d.head == null ? 1 : (d.head![9] as int) + 1;
      final version = d.head == null
          ? 0
          : (d.head![10] as int) +
                (d.formatVersion == 2 && d.head![15] == 1 ? 0 : 1);
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final headLocator = PrivateFileLocator.fromReferenceId(
        d.headReference,
      ).value;
      final revisionLocator = PrivateFileLocator.fromReferenceId(
        d.revisionReference,
      ).value;
      final origin = r.actor == PrivateWorkspaceActor.backgroundReview
          ? 'review'
          : r.actor.name;
      int fileId;
      if (d.head == null) {
        await _workspaceStep(
          () => _statement(
            'INSERT INTO workspace_files '
            '(file_uuid,scope,project_id,conversation_id,path,name,mime_type,kind,size_bytes,content_hash,'
            'storage_path,extracted_text,origin,origin_run_id,sync_id,pending_sync,sync_disposition,created_at,updated_at) '
            'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?,?,?)',
            [
              r.fileUuid,
              r.scope.name,
              r.scope == PrivateWorkspaceScope.project ? r.scopeId : null,
              r.scope == PrivateWorkspaceScope.chat ? r.scopeId : null,
              r.path,
              r.path.split('/').last,
              r.mimeType,
              r.kind.name,
              target.binding.logicalLength,
              proof.logicalSha256,
              headLocator,
              authoredText,
              origin,
              r.originRunId,
              r.fileUuid,
              'eligible',
              now,
              now,
            ],
          ),
          check,
        );
        final inserted = await _workspaceStep(() => _workspaceHead(r), check);
        if (inserted == null || inserted[1] != r.fileUuid) {
          throw StateError('Workspace insert receipt unavailable');
        }
        fileId = inserted[0] as int;
      } else {
        fileId = d.head![0] as int;
        final changed = await _workspaceStep(
          () => _update(
            'UPDATE workspace_files SET size_bytes=?,storage_path=?,mime_type=?,'
            'content_hash=?,extracted_text=?,current_revision=?,local_revision=?,origin=?,origin_run_id=?,updated_at=?,'
            "pending_sync=1,sync_disposition='eligible' WHERE id=? AND file_uuid=? AND scope=? AND project_id IS ? "
            'AND conversation_id IS ? AND path=? AND storage_path IS ? AND size_bytes IS ? AND content_hash IS ? '
            'AND current_revision=? AND local_revision=? AND is_deleted=0 AND legacy_project_file_id IS NULL '
            'AND legacy_agent_workspace_file_id IS NULL AND updated_at=? '
            '${d.formatVersion == 2 ? "AND pending_sync=?" : ""}',
            [
              target.binding.logicalLength,
              headLocator,
              r.mimeType,
              proof.logicalSha256,
              authoredText,
              revision,
              version,
              origin,
              r.originRunId,
              now,
              ...d.head!.take(11),
              d.head![14],
              if (d.formatVersion == 2) d.head![15],
            ],
          ),
          check,
        );
        if (changed != 1) {
          throw StateError('Workspace head CAS changed');
        }
      }
      await _workspaceStep(
        () => _statement(
          'INSERT INTO workspace_file_revisions '
          '(file_id,revision_number,storage_path,size_bytes,content_hash,mime_type,actor,origin_run_id,created_at) '
          'VALUES (?,?,?,?,?,?,?,?,?)',
          [
            fileId,
            revision,
            revisionLocator,
            target.binding.logicalLength,
            proof.logicalSha256,
            r.mimeType,
            r.actor.name,
            r.originRunId,
            now,
          ],
        ),
        check,
      );
      final rows = await _workspaceStep(
        () => _rows(
          'SELECT id FROM workspace_file_revisions WHERE file_id=? AND revision_number=?',
          [fileId, revision],
        ),
        check,
      );
      final revisionId = rows.single.read<int>('id');
      final old = d.original?.reference;
      if (old == null) {
        await _workspaceInsertReference(
          d.headReference,
          'workspaceHead',
          fileId,
          target,
          check,
        );
      } else {
        final changed = await _workspaceStep(
          () => _update(
            "UPDATE private_file_references SET storage_kind='private',"
            'legacy_locator=NULL,source_fingerprint=NULL,object_id=?,revision=?,reference_version=reference_version+1 '
            "WHERE owner_namespace=? AND reference_id=? AND owner_kind='workspaceHead' AND entity_id=? AND slot='bytes' "
            'AND storage_kind IS ? AND reference_version IS ? AND legacy_locator IS ? AND source_fingerprint IS ? '
            'AND object_id IS ? AND revision IS ?',
            [
              target.binding.objectId,
              target.binding.revision,
              owner.namespace,
              d.headReference,
              fileId.toString(),
              ...old,
            ],
          ),
          check,
        );
        if (changed != 1) {
          throw StateError('Workspace reference CAS changed');
        }
      }
      await _workspaceInsertReference(
        d.revisionReference,
        'workspaceRevision',
        revisionId,
        target,
        check,
      );
      final receipt = [
        fileId,
        revisionId,
        revision,
        version,
        old == null ? 0 : (old[1] as int) + 1,
      ];
      final next = _WorkspacePublicationData.decode(
        _WorkspacePublicationData(
          r,
          d.head,
          d.original,
          d.headReference,
          d.revisionReference,
          d.target,
          receipt,
          formatVersion: d.formatVersion,
        ).encode(),
      );
      final changed = await _workspaceStep(
        () => _update(
          "UPDATE private_file_operations SET reference_id=?,expected_reference_version=?,expected_references_json=?,phase='committed' "
          "WHERE owner_namespace=? AND operation_id=? AND phase='verified' AND expected_references_json=? AND process_nonce=? AND graph_generation=?",
          [
            d.headReference,
            receipt[4],
            next.encode(),
            owner.namespace,
            id,
            d.encode(),
            owner.processNonce,
            owner.generation,
          ],
        ),
        check,
      );
      if (changed != 1) {
        throw StateError('Workspace journal CAS changed');
      }
      final live = await _workspaceStep(
        () => _update(
          "UPDATE private_file_objects SET state='live' "
          "WHERE owner_namespace=? AND object_id=? AND revision=? AND state='verified' AND logical_length=? "
          'AND logical_sha256=? AND ciphertext_sha256=? AND ciphertext_length=? AND format_version=1 AND key_id=1',
          [
            owner.namespace,
            target.binding.objectId,
            target.binding.revision,
            target.binding.logicalLength,
            proof.logicalSha256,
            proof.ciphertextSha256,
            proof.ciphertextLength,
          ],
        ),
        check,
      );
      if (live != 1) {
        throw StateError('Workspace object CAS changed');
      }
      final committed = await _workspaceStep(() => _operation(id), check);
      await _workspaceStep(
        () => _assertWorkspaceInstalledHead(next, target, check),
        check,
      );
      await _workspaceStep(
        () => _assertWorkspaceCommitted(
          committed,
          next,
          fresh: true,
          check: check,
        ),
        check,
      );
      return PrivateWorkspacePublicationReceipt(
        fileId: fileId,
        revisionId: revisionId,
        fileUuid: r.fileUuid,
        revision: revision,
        localRevision: version,
        headLocator: headLocator,
        revisionLocator: revisionLocator,
        headReferenceVersion: receipt[4],
      );
    });
  });

  Future<void> _workspaceInsertReference(
    String ref,
    String kind,
    int entity,
    PrivateFileTarget target,
    void Function()? check,
  ) => _workspaceStep(
    () => _statement(
      'INSERT INTO private_file_references '
      '(owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,object_id,revision) '
      "VALUES (?,?,?,?,'bytes','private',?,?)",
      [
        owner.namespace,
        ref,
        kind,
        entity.toString(),
        target.binding.objectId,
        target.binding.revision,
      ],
    ),
    check,
  );

  Future<void> _validateWorkspaceObserved(int entity, String reference) async {
    final spec = _legacyFeatures.singleWhere(
      (s) => s.kind == PrivateFileLegacyFeature.workspaceHead,
    );
    final f = await _featureValues(spec, entity);
    final r = await _referenceValues(reference, spec, entity);
    final o = await _objectValues(r);
    _PublicationData.decode(
      _PublicationData(reference, spec.kind, entity, f, r, o, null).encode(),
    );
  }

  Future<void> _assertWorkspaceInstalledHead(
    _WorkspacePublicationData d,
    PrivateFileTarget target,
    void Function()? check,
  ) async {
    final head = await _workspaceStep(() => _workspaceHead(d.request), check);
    final receipt = d.receipt!;
    if (head == null ||
        head[0] != receipt[0] ||
        head[1] != d.request.fileUuid ||
        head[6] != PrivateFileLocator.fromReferenceId(d.headReference).value ||
        head[7] != target.binding.logicalLength ||
        head[8] != target.proof!.logicalSha256 ||
        head[9] != receipt[2] ||
        head[10] != receipt[3]) {
      throw StateError('Workspace installed head disagrees');
    }
    final spec = _legacyFeatures.singleWhere(
      (s) => s.kind == PrivateFileLegacyFeature.workspaceHead,
    );
    final ref = await _workspaceStep(
      () => _referenceValues(d.headReference, spec, receipt[0], fresh: true),
      check,
    );
    if (jsonEncode(ref) !=
        jsonEncode([
          'private',
          receipt[4],
          null,
          null,
          target.binding.objectId,
          target.binding.revision,
        ])) {
      throw StateError('Workspace installed head reference disagrees');
    }
  }

  /// The immutable revision remains the commit witness even after the head advances.
  Future<void> _assertWorkspaceCommitted(
    QueryRow op,
    _WorkspacePublicationData d, {
    bool fresh = false,
    void Function()? check,
  }) async {
    Future<T> read<T>(Future<T> Function() work) =>
        fresh ? _workspaceStep(work, check) : work();
    final receipt = d.receipt;
    if (receipt == null) {
      throw StateError('Workspace receipt missing');
    }
    final target = await read(
      () => _workspaceTarget(op, d, fresh: fresh, check: check),
    );
    final proof = target.proof;
    final rows = await read(
      () => _rows(
        'SELECT w.file_uuid,w.scope,w.project_id,w.conversation_id,r.storage_path,'
        'r.size_bytes,r.content_hash,r.revision_number,r.file_id FROM workspace_file_revisions r '
        'JOIN workspace_files w ON w.id=r.file_id WHERE r.id=?',
        [receipt[1]],
      ),
    );
    if (proof == null || rows.length != 1) {
      throw StateError('Workspace immutable commit witness missing');
    }
    final row = rows.single;
    if (row.read<String>('file_uuid') != d.request.fileUuid ||
        row.read<String>('scope') != d.request.scope.name ||
        row.readNullable<int>('project_id') !=
            (d.request.scope == PrivateWorkspaceScope.project
                ? d.request.scopeId
                : null) ||
        row.readNullable<int>('conversation_id') !=
            (d.request.scope == PrivateWorkspaceScope.chat
                ? d.request.scopeId
                : null) ||
        row.read<String>('storage_path') !=
            PrivateFileLocator.fromReferenceId(d.revisionReference).value ||
        row.read<int>('size_bytes') != target.binding.logicalLength ||
        row.readNullable<String>('content_hash') != proof.logicalSha256 ||
        row.read<int>('revision_number') != receipt[2] ||
        row.read<int>('file_id') != receipt[0]) {
      throw StateError('Workspace immutable commit witness changed');
    }
    final spec = _legacyFeatures.singleWhere(
      (s) => s.kind == PrivateFileLegacyFeature.workspaceRevision,
    );
    final ref = await read(
      () =>
          _referenceValues(d.revisionReference, spec, receipt[1], fresh: fresh),
    );
    if (jsonEncode(ref) !=
        jsonEncode([
          'private',
          0,
          null,
          null,
          target.binding.objectId,
          target.binding.revision,
        ])) {
      throw StateError('Workspace committed revision reference changed');
    }
    final object = await read(() => _objectValues(ref, fresh: fresh));
    if (object == null ||
        object[8] != 'live' ||
        object[2] != target.binding.logicalLength ||
        object[3] != proof.logicalSha256 ||
        object[4] != proof.ciphertextSha256 ||
        object[5] != proof.ciphertextLength) {
      throw StateError('Workspace committed object changed');
    }
  }

  /// Holds global SQL reference/lease proof through exact joined native retirement.
  Future<PrivateFilePreparedDisposition> retireWorkspaceBytes(
    String id,
    Future<void> Function(PrivateFilePreparedDisposition, PrivateFileTarget)
    retire,
  ) => _run(
    () => _transaction(() async {
      if (owner.hasRetainedNativeHandles) {
        throw StateError('Workspace native ownership unsettled');
      }
      final op = await _operation(id);
      final d = _workspaceData(op);
      final leases = await _rows(
        "SELECT lease_id FROM private_file_leases WHERE owner_namespace=? AND operation_id=? "
        "AND kind='producer' AND state!='closed'",
        [owner.namespace, id],
      );
      if (leases.isNotEmpty) {
        await closeProducer(id);
      }
      final target = await _workspaceTarget(op, d);
      final phase = op.read<String>('phase');
      if (d.receipt != null) {
        await _assertWorkspaceCommitted(op, d);
        await retire(PrivateFilePreparedDisposition.committed, target);
        return PrivateFilePreparedDisposition.committed;
      }
      if (!const [
        'planned',
        'written',
        'verified',
        'abortPending',
        'aborted',
      ].contains(phase)) {
        throw StateError('Workspace commit settlement unknown');
      }
      // Reread the actual logical tuple in the original DB; a competing insertion
      // may exist, but must never be overwritten or mistaken for this candidate.
      final head = await _workspaceHead(d.request);
      if (d.original case final old?) {
        await _validateWorkspaceObserved(old.entityId, old.referenceId);
      }
      if (head != null &&
          (d.original == null || head[0] != d.original!.entityId)) {
        final locator = PrivateFileLocator.parseIfPrivate(head[6] as String);
        final spec = _legacyFeatures.singleWhere(
          (s) => s.kind == PrivateFileLegacyFeature.workspaceHead,
        );
        final f = await _featureValues(spec, head[0] as int);
        if (locator != null) {
          await _validateWorkspaceObserved(head[0] as int, locator.referenceId);
        } else {
          _PublicationData.decode(
            _PublicationData(
              d.headReference,
              spec.kind,
              head[0] as int,
              f,
              null,
              null,
              null,
            ).encode(),
          );
        }
      }
      final rows = await _rows(
        'SELECT state,logical_length,format_version,key_id,'
        '(SELECT COUNT(*) FROM private_file_references r WHERE r.owner_namespace=o.owner_namespace '
        'AND r.object_id=o.object_id AND r.revision=o.revision) borrowed,'
        '(SELECT COUNT(*) FROM private_file_leases l WHERE l.owner_namespace=o.owner_namespace '
        "AND l.object_id=o.object_id AND l.revision=o.revision AND l.state!='closed') unsettled "
        'FROM private_file_objects o WHERE owner_namespace=? AND object_id=? AND revision=?',
        [owner.namespace, target.binding.objectId, target.binding.revision],
      );
      if (rows.length != 1 ||
          !const [
            'planned',
            'verified',
          ].contains(rows.single.read<String>('state')) ||
          rows.single.read<int>('logical_length') !=
              target.binding.logicalLength ||
          rows.single.read<int>('format_version') != 1 ||
          rows.single.read<int>('key_id') != 1 ||
          rows.single.read<int>('borrowed') != 0 ||
          rows.single.read<int>('unsettled') != 0) {
        throw StateError('Workspace candidate authority unknown');
      }
      if (phase != 'aborted' && phase != 'abortPending') {
        await markAbortPending(id, AppErrorCode.privateFileManifestInvalid);
      }
      await retire(PrivateFilePreparedDisposition.unpublished, target);
      return PrivateFilePreparedDisposition.unpublished;
    }),
  );
}

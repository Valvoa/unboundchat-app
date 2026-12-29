// SPDX-License-Identifier: MIT
part of 'private_file_manifest.dart';

/// Opaque selected feature/reference/object tuple. Only this manifest can mint
/// it; durable consumer admission rechecks the original tuple in its own TX.
final class PrivateWorkspaceReadCapture {
  PrivateWorkspaceReadCapture._(
    this._manifest,
    this._generation,
    this._selection,
    this.metadata,
    this.target,
    List<Object?> tuple, [
    this._deletedHistory,
  ]) : _tuple = List.unmodifiable(tuple);
  final PrivateFileManifest _manifest;
  final int _generation;
  final PrivateWorkspaceReadSelection _selection;
  final List<Object?> _tuple;
  final PrivateWorkspaceSnapshotMetadata metadata;
  final PrivateFileTarget target;
  final _WorkspaceDeletedHistoryAdmission? _deletedHistory;
}

/// Static scoped snapshot queries in the original manifest database.
extension PrivateWorkspaceSnapshotAdmission on PrivateFileManifest {
  Future<PrivateWorkspaceReadCapture> captureWorkspaceRead(
    PrivateWorkspaceReadSelection selection,
    void Function()? check,
  ) => _run(
    () => _workspaceStep(
      () => _transaction(() => _captureWorkspaceRead(selection, check)),
      check,
    ),
  );

  Future<PrivateWorkspaceReadCapture> _captureWorkspaceRead(
    PrivateWorkspaceReadSelection s,
    void Function()? check, {
    _WorkspaceDeletedHistoryAdmission? deletedHistory,
  }) async {
    final history = s.historicalRevision != null;
    if (deletedHistory != null) {
      if (!history) throw StateError('Deleted history never grants live read');
      await _assertDeletedHistoryAdmission(deletedHistory, check);
    }
    final rows = await _workspaceStep(
      () => _rows(
        'SELECT w.id file_id,w.file_uuid,w.scope,w.project_id,w.conversation_id,w.path,w.kind,'
        'w.current_revision,w.local_revision,w.updated_at head_updated_at,'
        'w.legacy_project_file_id,w.legacy_agent_workspace_file_id,'
        '${history ? "r.id" : "w.id"} entity_id,'
        '${history ? "r.revision_number" : "w.current_revision"} selected_revision,'
        '${history ? "r.storage_path" : "w.storage_path"} locator,'
        '${history ? "r.size_bytes" : "w.size_bytes"} length,'
        '${history ? "r.content_hash" : "w.content_hash"} hash,'
        '${history ? "r.mime_type" : "w.mime_type"} mime,'
        '${history ? "r.actor" : "w.origin"} writer,'
        '${history ? "r.created_at" : "w.updated_at"} source_updated_at '
        'FROM workspace_files w '
        '${history ? "JOIN workspace_file_revisions r ON r.file_id=w.id AND r.revision_number=? " : ""}'
        'WHERE w.scope=? AND w.project_id IS ? AND w.conversation_id IS ? '
        'AND w.path=? AND w.is_deleted=${deletedHistory == null ? 0 : 1} LIMIT 2',
        [
          if (history) s.historicalRevision,
          s.scope.name,
          s.scope == PrivateWorkspaceScope.project ? s.scopeId : null,
          s.scope == PrivateWorkspaceScope.chat ? s.scopeId : null,
          s.path,
        ],
      ),
      check,
    );
    if (rows.length != 1) {
      throw StateError('Workspace snapshot unavailable');
    }
    final row = rows.single;
    final uuid = row.read<String>('file_uuid');
    final current = row.read<int>('current_revision');
    final size = row.read<int>('length');
    final hash = row.readNullable<String>('hash');
    final mime = row.readNullable<String>('mime');
    final writer = row.read<String>('writer');
    PrivateWorkspaceReadSelection(
      scope: s.scope,
      scopeId: s.scopeId,
      path: s.path,
      expectedFileUuid: uuid,
      expectedCurrentRevision: current,
      historicalRevision: row.read<int>('selected_revision'),
    );
    if ((s.expectedFileUuid != null && s.expectedFileUuid != uuid) ||
        (s.expectedCurrentRevision != null &&
            s.expectedCurrentRevision != current) ||
        size < 0 ||
        size > 25 * 1024 * 1024 ||
        hash == null ||
        writer.length > 32 ||
        (mime != null &&
            (mime.length > 127 ||
                mime.contains('\r') ||
                mime.contains('\n')))) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    // This method never opens legacy paths, even for a malformed reserved tag.
    final id = PrivateFileLocator.parse(
      row.read<String>('locator'),
    ).referenceId;
    final kind = history
        ? PrivateFileLegacyFeature.workspaceRevision
        : PrivateFileLegacyFeature.workspaceHead;
    final spec = _legacyFeatures.singleWhere((f) => f.kind == kind);
    final entity = row.read<int>('entity_id');
    final feature = await _workspaceStep(
      () => _featureValues(spec, entity, fresh: true),
      check,
    );
    if (feature[0] != row.read<String>('locator') ||
        feature[1] != size ||
        feature[2] != hash ||
        feature[4] != row.read<int>('selected_revision') ||
        feature[5] != 0) {
      throw StateError('Workspace source tuple disagrees');
    }
    final reference = await _workspaceStep(
      () => _referenceValues(id, spec, entity, fresh: true),
      check,
    );
    final object = await _workspaceStep(
      () => _objectValues(reference, fresh: true),
      check,
    );
    _PublicationData.decode(
      _PublicationData(
        id,
        kind,
        entity,
        feature,
        reference,
        object,
        null,
      ).encode(),
    );
    if (object == null || object[8] != 'live') {
      throw StateError('Workspace snapshot object not live');
    }
    final target = await _workspaceStep(
      () => liveTarget(
        PrivateFileBinding(
          owner: owner.identity,
          objectId: object[0] as String,
          revision: object[1] as int,
          logicalLength: size,
        ),
      ),
      check,
    );
    final proof = target?.proof;
    if (target == null || proof == null || proof.logicalSha256 != hash) {
      throw StateError('Workspace snapshot proof disagrees');
    }
    final metadata = PrivateWorkspaceSnapshotMetadata(
      fileUuid: uuid,
      scope: s.scope,
      scopeId: s.scopeId,
      path: s.path,
      kind: PrivateWorkspaceKind.values.byName(row.read<String>('kind')),
      mimeType: mime,
      revision: row.read<int>('selected_revision'),
      currentRevision: current,
      sizeBytes: size,
      contentHash: hash,
      updatedAtSeconds: row.read<int>('source_updated_at'),
      writer: writer,
    );
    return PrivateWorkspaceReadCapture._(
      this,
      owner.generation,
      s,
      metadata,
      target,
      [
        for (final key in const [
          'file_id',
          'file_uuid',
          'scope',
          'project_id',
          'conversation_id',
          'path',
          'kind',
          'current_revision',
          'local_revision',
          'head_updated_at',
          'legacy_project_file_id',
          'legacy_agent_workspace_file_id',
          'entity_id',
          'selected_revision',
          'locator',
          'length',
          'hash',
          'mime',
          'writer',
          'source_updated_at',
        ])
          row.data[key],
        ...reference!,
        ...object,
      ],
      deletedHistory,
    );
  }

  Future<void> _assertWorkspaceReadCapture(
    PrivateWorkspaceReadCapture captured,
    void Function()? check,
  ) async {
    if (!identical(captured._manifest, this) ||
        captured._generation != owner.generation) {
      throw StateError('Workspace snapshot owner changed');
    }
    final actual = await _captureWorkspaceRead(
      captured._selection,
      check,
      deletedHistory: captured._deletedHistory,
    );
    if (jsonEncode(actual._tuple) != jsonEncode(captured._tuple)) {
      throw StateError('Workspace snapshot source changed before admission');
    }
  }

  /// Joins the selected feature check and original readStream lease insert.
  Future<PrivateFileConsumerLease> beginWorkspaceRead(
    PrivateWorkspaceReadCapture captured,
    String operationId,
    void Function()? check,
  ) {
    if (captured._deletedHistory != null) {
      throw StateError('Deleted history admission cannot read bytes');
    }
    return _beginConsumer(
      operationId: operationId,
      binding: captured.target.binding,
      pathConsumer: false,
      workspaceCapture: captured,
      checkCurrent: check,
    );
  }

  Future<PrivateFileConsumerLease> _beginConsumer({
    required String operationId,
    required PrivateFileBinding binding,
    required bool pathConsumer,
    PrivateWorkspaceReadCapture? workspaceCapture,
    void Function()? checkCurrent,
  }) => _run(() async {
    Future<T> step<T>(Future<T> Function() work) =>
        workspaceCapture == null ? work() : _workspaceStep(work, checkCurrent);
    _id(operationId);
    if (binding.owner != owner.identity) {
      throw ArgumentError('Private file owner mismatch');
    }
    final raw = await step(_readBootstrap);
    final composite = _isComposite(raw)
        ? await step(() => _compositePool(raw!))
        : null;
    final ids = composite?.consumers ?? _bootstrapIds(raw, allowLegacy: false);
    if (composite != null &&
        (composite.operation.read<String>('phase') != 'deletePending' ||
            composite.operation.read<String>('process_nonce') !=
                owner.processNonce ||
            composite.operation.read<int>('graph_generation') !=
                owner.generation)) {
      throw StateError('Original cleanup recovery required');
    }
    final pending = await step(
      () => _rows(
        "SELECT * FROM private_file_operations WHERE owner_namespace = ? AND phase NOT IN ('done','aborted') LIMIT 9",
        [owner.namespace],
      ),
    );
    final consumerPending = pending
        .where((r) => r.read<String>('operation_id') != composite?.cleanup)
        .toList();
    if (consumerPending.length != ids.length ||
        consumerPending.any(
          (row) =>
              !PrivateFileManifest._consumerKinds.contains(
                row.read<String>('kind'),
              ) ||
              !ids.contains(row.read<String>('operation_id')) ||
              row.read<String>('process_nonce') != owner.processNonce ||
              row.read<int>('graph_generation') != owner.generation,
        )) {
      throw StateError('Private file recovery required');
    }
    final leases = await step(
      () => _rows(
        "SELECT * FROM private_file_leases WHERE owner_namespace = ? AND state != 'closed' LIMIT 9",
        [owner.namespace],
      ),
    );
    final consumerLeases = leases
        .where((r) => r.read<String>('operation_id') != composite?.cleanup)
        .toList();
    if (consumerLeases.length != consumerPending.length ||
        consumerLeases.any(
          (row) =>
              row.read<String>('kind') != 'consumer' ||
              !ids.contains(row.read<String>('operation_id')) ||
              row.read<String>('process_nonce') != owner.processNonce ||
              row.read<int>('graph_generation') != owner.generation ||
              !const ['planned', 'active'].contains(row.read<String>('state')),
        )) {
      throw StateError('Private file consumer lease authority changed');
    }
    if (consumerLeases.length >= PrivateFileManifest.maximumConsumerLeases) {
      throw StateError('Private file consumers are busy');
    }
    final slots = <int>{};
    for (final row in consumerLeases) {
      final match = RegExp(
        r'^consumer_([0-7])_([A-Za-z0-9_-]{1,96})$',
      ).firstMatch(row.read<String>('lease_id'));
      if (match == null || !slots.add(int.parse(match.group(1)!))) {
        throw StateError('Private file consumer slots disagree');
      }
    }
    final slot = List.generate(
      PrivateFileManifest.maximumConsumerLeases,
      (index) => index,
    ).firstWhere((slot) => !slots.contains(slot));
    final leaseId = 'consumer_${slot}_$operationId';
    _id(leaseId);
    final kind = pathConsumer ? 'readPath' : 'readStream';
    final record = composite == null
        ? _consumerBootstrap([...ids, operationId])
        : _compositeBootstrap([...ids, operationId], composite.cleanup);
    try {
      await step(() => _writeBootstrap(record));
      await step(
        () => _transaction(() async {
          if (workspaceCapture != null) {
            await _assertWorkspaceReadCapture(workspaceCapture, checkCurrent);
          }
          final target = await step(
            () => _rows(
              "SELECT logical_length FROM private_file_objects WHERE owner_namespace = ? AND object_id = ? AND revision = ? AND state = 'live'",
              [owner.namespace, binding.objectId, binding.revision],
            ),
          );
          if (target.length != 1 ||
              target.single.read<int>('logical_length') !=
                  binding.logicalLength) {
            throw StateError('Private file consumer target changed');
          }
          await step(
            () => _statement(
              'INSERT INTO private_file_operations (owner_namespace,operation_id,process_nonce,graph_generation,kind,target_object_id,target_revision) VALUES (?,?,?,?,?,?,?)',
              [
                owner.namespace,
                operationId,
                owner.processNonce,
                owner.generation,
                kind,
                binding.objectId,
                binding.revision,
              ],
            ),
          );
          await step(
            () => _statement(
              "INSERT INTO private_file_leases (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind) VALUES (?,?,?,?,?,?,?,'consumer')",
              [
                owner.namespace,
                leaseId,
                operationId,
                binding.objectId,
                binding.revision,
                owner.processNonce,
                owner.generation,
              ],
            ),
          );
        }),
      );
    } catch (error, stackTrace) {
      if (await _readBootstrap() == record) {
        await _removeBootstrap(operationId);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
    return PrivateFileConsumerLease(
      operationId: operationId,
      leaseId: leaseId,
      slot: slot,
      binding: binding,
      kind: kind,
      processNonce: owner.processNonce,
      generation: owner.generation,
      state: 'planned',
    );
  });
}

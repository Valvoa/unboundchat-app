// SPDX-License-Identifier: MIT
part of 'private_file_manifest.dart';

// All feature identifiers and SQL expressions are fixed source, never journal
// input. Capture uses this same projection as publication and retirement.
final class _LegacyFeatureSql {
  const _LegacyFeatureSql(
    this.kind,
    this.table,
    this.locator,
    this.length,
    this.hash,
    this.version,
    this.revision,
    this.deleted,
  );
  final PrivateFileLegacyFeature kind;
  final String table;
  final String locator;
  final String length;
  final String hash;
  final String version;
  final String revision;
  final String deleted;
  String get projection =>
      "SELECT '${kind.name}' kind, CAST(id AS TEXT) entity, "
      "$locator locator, $length length, $hash hash, $version version, "
      "$revision revision, $deleted deleted FROM $table";
}

const _legacyFeatures = [
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.attachmentBody,
    'attachments',
    'file_path',
    'file_size',
    'NULL',
    '0',
    '0',
    '0',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.attachmentThumbnail,
    'attachments',
    'thumbnail_path',
    'NULL',
    'NULL',
    '0',
    '0',
    '0',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.workspaceHead,
    'workspace_files',
    'storage_path',
    'size_bytes',
    'content_hash',
    'local_revision',
    'current_revision',
    'is_deleted',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.workspaceRevision,
    'workspace_file_revisions',
    'storage_path',
    'size_bytes',
    'content_hash',
    '0',
    'revision_number',
    '0',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.projectHead,
    'project_files',
    'file_path',
    'file_size',
    'content_hash',
    'local_revision',
    'current_revision',
    'is_deleted',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.projectRevision,
    'project_file_revisions',
    'file_path',
    'file_size',
    'content_hash',
    '0',
    'revision_number',
    '0',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.agentHead,
    'agent_workspace_files',
    'file_path',
    'file_size',
    'NULL',
    'local_revision',
    '0',
    'is_deleted',
  ),
  _LegacyFeatureSql(
    PrivateFileLegacyFeature.agentRevision,
    'agent_artifact_revisions',
    'file_path',
    'file_size',
    'content_hash',
    '0',
    'revision_number',
    '0',
  ),
];

String get _legacyFeatureProjection =>
    _legacyFeatures.map((s) => s.projection).join(' UNION ALL ');

final class _MigrationCapture {
  const _MigrationCapture(this.cursor, this.count, this.sealed);
  final String? cursor;
  final int count;
  final bool sealed;
  String encode() => jsonEncode({
    'version': 1,
    'cursor': cursor,
    'count': count,
    'sealed': sealed,
  });
  static _MigrationCapture decode(String raw) {
    if (utf8.encode(raw).length > 512) {
      throw const FormatException('Invalid alias group capture');
    }
    final value = jsonDecode(raw);
    if (value is! Map<String, dynamic> ||
        value.length != 4 ||
        value['version'] != 1 ||
        value['count'] is! int ||
        (value['count'] as int) < 0 ||
        value['sealed'] is! bool ||
        (value['cursor'] != null && value['cursor'] is! String)) {
      throw const FormatException('Invalid alias group capture');
    }
    final cursor = value['cursor'] as String?;
    if ((cursor != null &&
            !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(cursor)) ||
        ((value['count'] == 0) != (cursor == null)) ||
        (value['sealed'] == true && value['count'] == 0)) {
      throw const FormatException('Invalid alias group cursor');
    }
    return _MigrationCapture(
      cursor,
      value['count'] as int,
      value['sealed'] as bool,
    );
  }
}

// INTEGER primary-key lookups may only use a canonical decimal entity. A cast
// of '01', '1x', or an overflowing integer must never borrow row 1 authority.
int _migrationFeatureEntity(String raw) {
  final value = int.tryParse(raw);
  if (value == null || value.toString() != raw) {
    throw StateError('Invalid canonical feature entity');
  }
  return value;
}

String _migrationMemberId(String group, String reference) => crypto.sha256
    .convert(
      utf8.encode(jsonEncode(['private-file-alias:v1', group, reference])),
    )
    .toString();

/// Bounded inactive migration operations in the existing manifest library.
/// Every entry requires real closed maintenance; no application graph calls it.
extension PrivateFileMigrationJournal on PrivateFileManifest {
  /// Creates one root bootstrap and one immutable target, without alias arrays.
  Future<void> beginLegacyGroup({
    required String groupId,
    required PrivateFileBinding binding,
    required String sourceLocator,
    required String logicalSha256,
  }) => _run(() async {
    owner.requireClosedMaintenance();
    _id(groupId);
    if (groupId.length > 119) throw ArgumentError('Alias group ID too long');
    if (binding.owner != owner.identity ||
        sourceLocator.isEmpty ||
        utf8.encode(sourceLocator).length > 4096 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(logicalSha256)) {
      throw ArgumentError('Invalid legacy group binding');
    }
    final pending = await hasUnsettledPrivateWork();
    owner.requireClosedMaintenance();
    if (pending) throw StateError('Private file recovery required');
    // Bootstrap precedes SQL. An interrupted or failed transaction retains the
    // exact root journal; recovery must not silently erase missing-key debt.
    await _writeBootstrap(
      jsonEncode({
        'version': 1,
        'owner': owner.namespace,
        'operation': groupId,
      }),
    );
    owner.requireClosedMaintenance();
    await _transaction(() async {
      await _statement(
        'INSERT INTO private_file_objects (owner_namespace,object_id,revision,logical_length) VALUES (?,?,?,?)',
        [
          owner.namespace,
          binding.objectId,
          binding.revision,
          binding.logicalLength,
        ],
      );
      owner.requireClosedMaintenance();
      await _statement(
        "INSERT INTO private_file_operations (owner_namespace,operation_id,process_nonce,graph_generation,kind,source_locator,source_fingerprint,expected_references_json,target_object_id,target_revision) VALUES (?,?,?,?,'migrationGroup',?,?,?,?,?)",
        [
          owner.namespace,
          groupId,
          owner.processNonce,
          owner.generation,
          sourceLocator,
          logicalSha256,
          const _MigrationCapture(null, 0, false).encode(),
          binding.objectId,
          binding.revision,
        ],
      );
      owner.requireClosedMaintenance();
    });
  });

  Future<QueryRow> _group(String id) async {
    owner.requireClosedMaintenance();
    final root = await _operation(id);
    owner.requireClosedMaintenance();
    if (root.read<String>('kind') != 'migrationGroup') {
      throw StateError('Not a migration group');
    }
    _MigrationCapture.decode(root.read<String>('expected_references_json'));
    if (!RegExp(
      r'^[0-9a-f]{64}$',
    ).hasMatch(root.read<String>('source_fingerprint'))) {
      throw StateError('Invalid group fingerprint');
    }
    return root;
  }

  /// SQL and in-memory rows are each bounded to 128; cursor advance and every
  /// member insert share one actual transaction. IDs cannot exceed schema limits.
  Future<PrivateFileMigrationPage> captureLegacyGroupPage(
    String groupId, {
    String? afterReferenceId,
    int limit = 128,
  }) => _run(
    () => _transaction(() async {
      owner.requireClosedMaintenance();
      if (limit < 1 || limit > 128) {
        throw ArgumentError('Invalid capture limit');
      }
      final root = await _group(groupId);
      final capture = _MigrationCapture.decode(
        root.read<String>('expected_references_json'),
      );
      if (capture.sealed ||
          root.read<String>('phase') != 'planned' ||
          afterReferenceId != capture.cursor) {
        throw StateError('Alias capture cursor changed');
      }
      final rows = await _rows(
        'WITH features AS ($_legacyFeatureProjection) '
        "SELECT r.*,f.length feature_length,f.hash feature_hash,f.version feature_version,"
        "f.revision feature_revision,f.deleted feature_deleted FROM private_file_references r "
        "LEFT JOIN features f ON f.kind=r.owner_kind AND f.entity=r.entity_id "
        "AND f.locator=r.legacy_locator WHERE r.owner_namespace=? AND r.storage_kind='legacy' "
        "AND r.legacy_locator=? AND r.reference_id > ? ORDER BY r.reference_id LIMIT ?",
        [
          owner.namespace,
          root.read<String>('source_locator'),
          capture.cursor ?? '',
          limit,
        ],
      );
      owner.requireClosedMaintenance();
      for (final row in rows) {
        final kind = row.read<String>('owner_kind');
        final reference = row.read<String>('reference_id');
        _id(reference);
        _migrationFeatureEntity(row.read<String>('entity_id'));
        if (!_legacyFeatures.any((spec) => spec.kind.name == kind) ||
            row.readNullable<int>('feature_version') == null ||
            row.read<String>('slot') != 'bytes' ||
            row.read<String>('source_fingerprint') !=
                root.read<String>('source_fingerprint')) {
          throw StateError('Unsupported or changed feature alias');
        }
        final feature = jsonEncode({
          'version': 1,
          'group': groupId,
          'kind': kind,
          'entity': row.read<String>('entity_id'),
          'slot': 'bytes',
          'length': row.readNullable<int>('feature_length'),
          'hash': row.readNullable<String>('feature_hash'),
          'featureVersion': row.read<int>('feature_version'),
          'revision': row.read<int>('feature_revision'),
          'deleted': row.read<int>('feature_deleted'),
        });
        if (utf8.encode(feature).length > 1024) {
          throw StateError('Alias tuple too large');
        }
        await _statement(
          "INSERT INTO private_file_operations (owner_namespace,operation_id,process_nonce,graph_generation,kind,reference_id,expected_reference_version,source_fingerprint,source_locator,expected_references_json,target_object_id,target_revision) VALUES (?,?,?,?,'migrationAlias',?,?,?,?,?,?,?)",
          [
            owner.namespace,
            _migrationMemberId(groupId, reference),
            owner.processNonce,
            owner.generation,
            reference,
            row.read<int>('reference_version'),
            row.read<String>('source_fingerprint'),
            row.read<String>('legacy_locator'),
            feature,
            root.read<String>('target_object_id'),
            root.read<int>('target_revision'),
          ],
        );
        owner.requireClosedMaintenance();
      }
      final cursor = rows.isEmpty
          ? capture.cursor
          : rows.last.read<String>('reference_id');
      final next = _MigrationCapture(
        cursor,
        capture.count + rows.length,
        false,
      );
      final changed = await _update(
        'UPDATE private_file_operations SET expected_references_json=? '
        'WHERE owner_namespace=? AND operation_id=? AND expected_references_json=?',
        [next.encode(), owner.namespace, groupId, capture.encode()],
      );
      if (changed != 1) throw StateError('Alias capture changed');
      owner.requireClosedMaintenance();
      return PrivateFileMigrationPage(
        captured: rows.length,
        cursor: cursor,
        complete: rows.length < limit,
      );
    }),
  );

  /// Seals only a complete, unchanged current SQL feature and reference set.
  Future<void> sealCapturedGroup(String groupId) => _run(
    () => _transaction(() async {
      final root = await _group(groupId);
      final capture = _MigrationCapture.decode(
        root.read<String>('expected_references_json'),
      );
      if (root.read<String>('phase') != 'planned' ||
          capture.sealed ||
          capture.count == 0) {
        throw StateError('Alias group cannot seal');
      }
      await _validateMigrationGroupJournal(root);
      await _requireExactGroupSets(root, capture, published: false);
      owner.requireClosedMaintenance();
      final changed = await _update(
        'UPDATE private_file_operations SET expected_references_json=? '
        'WHERE owner_namespace=? AND operation_id=? AND expected_references_json=?',
        [
          _MigrationCapture(capture.cursor, capture.count, true).encode(),
          owner.namespace,
          groupId,
          capture.encode(),
        ],
      );
      if (changed != 1) throw StateError('Alias seal changed');
      owner.requireClosedMaintenance();
    }),
  );

  // Complete two-way equality lives in SQLite. No 10k-ID list is ever hydrated.
  // NULL-safe IS compares nullable hashes and thumbnail sizes without inference.
  Future<void> _requireExactGroupSets(
    QueryRow root,
    _MigrationCapture capture, {
    required bool published,
  }) async {
    final groupId = root.read<String>('operation_id');
    final namespace = owner.namespace;
    final locator = root.read<String>('source_locator');
    final object = root.read<String>('target_object_id');
    final revision = root.read<int>('target_revision');
    final rows = await _rows(
      'WITH features AS ($_legacyFeatureProjection), members AS ('
      "SELECT * FROM private_file_operations WHERE owner_namespace=? AND kind='migrationAlias' "
      "AND CASE WHEN json_valid(expected_references_json) THEN json_extract(expected_references_json,'\$.group')=? ELSE 0 END), aliases AS ("
      "SELECT * FROM private_file_references WHERE owner_namespace=? AND "
      '${published ? "storage_kind='private' AND object_id=? AND revision=?" : "storage_kind='legacy' AND legacy_locator=?"}) '
      'SELECT (SELECT COUNT(*) FROM members) count, '
      // EXCEPT builds finite SQL sets rather than rescanning every namespace
      // journal for each alias. Both directions preserve complete membership.
      'EXISTS(SELECT reference_id FROM aliases EXCEPT SELECT reference_id FROM members) OR '
      'EXISTS(SELECT reference_id FROM members EXCEPT SELECT reference_id FROM aliases) OR '
      'EXISTS(SELECT 1 FROM members m LEFT JOIN aliases a ON a.reference_id=m.reference_id '
      'LEFT JOIN features f ON f.kind=a.owner_kind AND f.entity=a.entity_id '
      'WHERE a.reference_id IS NULL OR m.target_object_id != ? OR m.target_revision != ? '
      'OR m.process_nonce != ? OR m.graph_generation != ? '
      "OR m.source_locator != ? OR m.source_fingerprint != ? "
      "OR a.reference_version != m.expected_reference_version + ${published ? 1 : 0} "
      '${published ? "" : "OR a.source_fingerprint != m.source_fingerprint "}'
      "OR a.owner_kind IS NOT json_extract(m.expected_references_json,'\$.kind') "
      "OR a.entity_id IS NOT json_extract(m.expected_references_json,'\$.entity') "
      "OR a.slot IS NOT json_extract(m.expected_references_json,'\$.slot') "
      '${published ? "OR f.locator IS NOT ('private-file:v1:' || a.reference_id) " : "OR f.locator IS NOT ? "}'
      'OR (f.length IS NOT NULL AND f.length != (SELECT logical_length '
      'FROM private_file_objects WHERE owner_namespace=m.owner_namespace '
      'AND object_id=m.target_object_id AND revision=m.target_revision)) '
      'OR (f.hash IS NOT NULL AND f.hash != m.source_fingerprint) '
      "OR f.length IS NOT json_extract(m.expected_references_json,'\$.length') "
      "OR f.hash IS NOT json_extract(m.expected_references_json,'\$.hash') "
      "OR f.version IS NOT json_extract(m.expected_references_json,'\$.featureVersion') "
      "OR f.revision IS NOT json_extract(m.expected_references_json,'\$.revision') "
      "OR f.deleted IS NOT json_extract(m.expected_references_json,'\$.deleted')) "
      'OR EXISTS(SELECT 1 FROM features f WHERE '
      '${published ? "f.locator IN (SELECT 'private-file:v1:' || reference_id FROM aliases)" : "f.locator=?"} '
      'AND NOT EXISTS(SELECT 1 FROM aliases a WHERE a.owner_kind=f.kind '
      'AND a.entity_id=f.entity)) mismatch',
      [
        namespace,
        groupId,
        namespace,
        if (published) ...[object, revision] else locator,
        object,
        revision,
        owner.processNonce,
        owner.generation,
        locator,
        root.read<String>('source_fingerprint'),
        if (!published) ...[locator, locator],
      ],
    );
    owner.requireClosedMaintenance();
    if (rows.single.read<int>('count') != capture.count ||
        rows.single.read<int>('mismatch') != 0) {
      throw StateError('Alias group set or actual feature changed');
    }
  }

  /// Commits feature locators, manifest aliases and group phase atomically.
  Future<void> commitExactFeatureAliases(String groupId) => _run(
    () => _transaction(() async {
      final root = await _group(groupId);
      final capture = _MigrationCapture.decode(
        root.read<String>('expected_references_json'),
      );
      if (!capture.sealed || root.read<String>('phase') != 'verified') {
        throw StateError('Alias group is not verified and sealed');
      }
      final debt = await _rows(
        "SELECT lease_id FROM private_file_leases "
        "WHERE owner_namespace=? AND state!='closed' LIMIT 1",
        [owner.namespace],
      );
      owner.requireClosedMaintenance();
      if (debt.isNotEmpty ||
          owner.hasActiveConsumers ||
          owner.hasRetainedNativeHandles) {
        throw StateError('Alias producer has not physically settled');
      }
      final target = await pendingTarget(groupId);
      owner.requireClosedMaintenance();
      if (target.formatVersion != 1 ||
          target.keyId != 1 ||
          target.proof == null ||
          target.proof!.logicalSha256 !=
              root.read<String>('source_fingerprint')) {
        throw StateError('Alias group fingerprint not authenticated');
      }
      await _validateMigrationGroupJournal(root);
      await _requireExactGroupSets(root, capture, published: false);
      var changedFeatures = 0;
      var changedRefs = 0;
      // Keep the enclosing transaction: no alias is visible before every exact
      // feature/ref CAS succeeds. Each page and native-to-Dart transfer is 128.
      // INTEGER and reference primary keys avoid correlated namespace scans.
      var cursor = '';
      while (true) {
        final members = await _rows(
          "SELECT * FROM private_file_operations WHERE owner_namespace=? "
          "AND kind='migrationAlias' AND target_object_id=? AND target_revision=? "
          'AND operation_id>? ORDER BY operation_id LIMIT 128',
          [
            owner.namespace,
            target.binding.objectId,
            target.binding.revision,
            cursor,
          ],
        );
        owner.requireClosedMaintenance();
        if (members.isEmpty) break;
        for (final member in members) {
          final doc =
              jsonDecode(member.read<String>('expected_references_json'))
                  as Map<String, dynamic>;
          final spec = _legacyFeatures.singleWhere(
            (s) => s.kind.name == doc['kind'],
          );
          final reference = member.read<String>('reference_id');
          final entity = _migrationFeatureEntity(doc['entity'] as String);
          final featureChanged = await _update(
            'UPDATE ${spec.table} SET ${spec.locator}=? WHERE id=? '
            'AND ${spec.locator} IS ? AND ${spec.length} IS ? '
            'AND ${spec.hash} IS ? AND ${spec.version} IS ? '
            'AND ${spec.revision} IS ? AND ${spec.deleted} IS ?',
            [
              'private-file:v1:$reference',
              entity,
              root.read<String>('source_locator'),
              doc['length'],
              doc['hash'],
              doc['featureVersion'],
              doc['revision'],
              doc['deleted'],
            ],
          );
          owner.requireClosedMaintenance();
          final refChanged = await _update(
            "UPDATE private_file_references SET storage_kind='private',legacy_locator=NULL,"
            'source_fingerprint=NULL,object_id=?,revision=?,reference_version=reference_version+1 '
            "WHERE owner_namespace=? AND reference_id=? AND storage_kind='legacy' "
            'AND reference_version=? AND legacy_locator IS ? AND source_fingerprint IS ? '
            'AND owner_kind=? AND entity_id=? AND slot=?',
            [
              target.binding.objectId,
              target.binding.revision,
              owner.namespace,
              reference,
              member.read<int>('expected_reference_version'),
              member.read<String>('source_locator'),
              member.read<String>('source_fingerprint'),
              doc['kind'],
              doc['entity'],
              doc['slot'],
            ],
          );
          owner.requireClosedMaintenance();
          if (featureChanged != 1 || refChanged != 1) {
            throw StateError('Alias feature or reference CAS changed');
          }
          changedFeatures += featureChanged;
          changedRefs += refChanged;
        }
        cursor = members.last.read<String>('operation_id');
      }
      if (changedFeatures != capture.count || changedRefs != capture.count) {
        throw StateError('Alias publication count changed');
      }
      final changedObject = await _update(
        "UPDATE private_file_objects SET state='live' WHERE owner_namespace=? "
        "AND object_id=? AND revision=? AND state='verified'",
        [
          owner.namespace,
          root.read<String>('target_object_id'),
          root.read<int>('target_revision'),
        ],
      );
      owner.requireClosedMaintenance();
      if (changedObject != 1) throw StateError('Alias object changed');
      await _setGroupPhase(root, 'verified', 'committed');
    }),
  );

  Future<void> _setGroupPhase(QueryRow root, String from, String to) async {
    final id = root.read<String>('operation_id');
    final capture = _MigrationCapture.decode(
      root.read<String>('expected_references_json'),
    );
    final changed = await _update(
      'UPDATE private_file_operations SET phase=? WHERE '
      'owner_namespace=? AND process_nonce=? AND graph_generation=? AND ('
      "(operation_id=? AND phase=?) OR (kind='migrationAlias' AND phase=? "
      "AND CASE WHEN json_valid(expected_references_json) THEN json_extract(expected_references_json,'\$.group')=? ELSE 0 END))",
      [
        to,
        owner.namespace,
        owner.processNonce,
        owner.generation,
        id,
        from,
        from == 'verified' ? 'planned' : from,
        id,
      ],
    );
    owner.requireClosedMaintenance();
    if (changed != capture.count + 1) {
      throw StateError('Alias journal count changed');
    }
  }

  /// Retirement proof is global across typed heads/revisions, raw aliases,
  /// workspace publication candidates and all nonclosed native leases.
  Future<bool> canRetireLegacyGroupSource(String groupId) => _run(() async {
    await validateRetiredReferences();
    final root = await _group(groupId);
    if (!const [
      'committed',
      'deletePending',
      'done',
    ].contains(root.read<String>('phase'))) {
      throw StateError('Alias group has not published');
    }
    final capture = _MigrationCapture.decode(
      root.read<String>('expected_references_json'),
    );
    await _validateMigrationGroupJournal(root);
    await _requireExactGroupSets(root, capture, published: true);
    final rows = await _rows(
      'WITH features AS ($_legacyFeatureProjection) SELECT '
      // Until A2-A5 provide complete canonical root adapters, any other legacy
      // locator or publication candidate could be a differently spelled alias.
      // Retain the source instead of treating raw URL/path equality as proof.
      "EXISTS(SELECT 1 FROM features WHERE locator IS NOT NULL AND locator!='' "
      "AND NOT EXISTS(SELECT 1 FROM private_file_references r "
      "JOIN private_file_objects o ON o.owner_namespace=r.owner_namespace "
      "AND o.object_id=r.object_id AND o.revision=r.revision "
      "WHERE r.owner_namespace=? AND r.storage_kind='private' AND o.state='live' "
      "AND r.owner_kind=features.kind AND r.entity_id=features.entity AND r.slot='bytes' "
      "AND features.locator=('private-file:v1:' || r.reference_id))) OR "
      "EXISTS(SELECT 1 FROM private_file_references WHERE storage_kind='legacy') OR "
      'EXISTS(SELECT 1 FROM workspace_publication_stages) OR '
      "EXISTS(SELECT 1 FROM private_file_leases WHERE state!='closed') AS borrowed",
      [owner.namespace],
    );
    owner.requireClosedMaintenance();
    return rows.single.read<int>('borrowed') == 0 &&
        !owner.hasActiveConsumers &&
        !owner.hasRetainedNativeHandles;
  });

  /// Keeps every member as cleanup debt until actual source retirement.
  Future<void> markGroupDeletePending(String groupId) => _run(
    () => _transaction(() async {
      final root = await _group(groupId);
      if (root.read<String>('phase') == 'done') return;
      if (root.read<String>('phase') == 'committed') {
        await _setGroupPhase(root, 'committed', 'deletePending');
      } else if (root.read<String>('phase') != 'deletePending') {
        throw StateError('Alias group cleanup not admitted');
      }
    }),
  );

  /// Caller invokes only after its actual native source has closed and unlink
  /// settled (or exact source was already absent after a prior joined unlink).
  Future<void> finishLegacyGroup(String groupId) => _run(() async {
    await _transaction(() async {
      final root = await _group(groupId);
      if (!await canRetireLegacyGroupSource(groupId)) {
        throw StateError('Legacy source still borrowed');
      }
      owner.requireClosedMaintenance();
      if (root.read<String>('phase') != 'done') {
        await _setGroupPhase(root, 'deletePending', 'done');
      }
    });
    await _removeBootstrap(groupId);
    owner.requireClosedMaintenance();
  });

  Future<void> _validateMigrationGroupJournal(QueryRow root) async {
    owner.requireClosedMaintenance();
    final id = root.read<String>('operation_id');
    final capture = _MigrationCapture.decode(
      root.read<String>('expected_references_json'),
    );
    _id(id);
    if (id.length > 119) throw StateError('Alias group ID too long');
    if (!RegExp(
          r'^[0-9a-f]{64}$',
        ).hasMatch(root.read<String>('source_fingerprint')) ||
        root.readNullable<String>('reference_id') != null ||
        root.readNullable<int>('expected_reference_version') != null) {
      throw StateError('Invalid alias group root');
    }
    // Validate every member in bounded pages before authority adoption. Unknown
    // rows never disappear behind the member filter or a producer bootstrap.
    String cursor = '';
    var count = 0;
    while (true) {
      final rows = await _rows(
        "SELECT * FROM private_file_operations WHERE owner_namespace=? "
        "AND kind='migrationAlias' AND target_object_id=? AND target_revision=? "
        'AND operation_id > ? ORDER BY operation_id LIMIT 128',
        [
          owner.namespace,
          root.read<String>('target_object_id'),
          root.read<int>('target_revision'),
          cursor,
        ],
      );
      owner.requireClosedMaintenance();
      for (final member in rows) {
        final raw = member.read<String>('expected_references_json');
        if (utf8.encode(raw).length > 1024) {
          throw StateError('Alias tuple too large');
        }
        final doc = jsonDecode(raw);
        if (doc is! Map<String, dynamic> ||
            doc.length != 10 ||
            doc['version'] != 1 ||
            doc['group'] != id ||
            doc['slot'] != 'bytes' ||
            !_legacyFeatures.any((s) => s.kind.name == doc['kind']) ||
            doc['entity'] is! String ||
            doc['featureVersion'] is! int ||
            doc['revision'] is! int ||
            doc['deleted'] is! int ||
            (doc['featureVersion'] as int) < 0 ||
            (doc['revision'] as int) < 0 ||
            !const [0, 1].contains(doc['deleted']) ||
            (doc['length'] != null &&
                (doc['length'] is! int || (doc['length'] as int) < 0)) ||
            (doc['hash'] != null && doc['hash'] is! String) ||
            member.read<String>('operation_id') !=
                _migrationMemberId(id, member.read<String>('reference_id')) ||
            member.read<String>('process_nonce') !=
                root.read<String>('process_nonce') ||
            member.read<int>('graph_generation') !=
                root.read<int>('graph_generation') ||
            member.read<String>('target_object_id') !=
                root.read<String>('target_object_id') ||
            member.read<int>('target_revision') !=
                root.read<int>('target_revision') ||
            member.read<String>('source_locator') !=
                root.read<String>('source_locator') ||
            member.read<String>('source_fingerprint') !=
                root.read<String>('source_fingerprint') ||
            member.read<String>('phase') !=
                (const [
                      'planned',
                      'written',
                      'verified',
                    ].contains(root.read<String>('phase'))
                    ? 'planned'
                    : root.read<String>('phase'))) {
          throw StateError('Alias member journal disagrees');
        }
      }
      for (final member in rows) {
        final doc =
            jsonDecode(member.read<String>('expected_references_json'))
                as Map<String, dynamic>;
        _migrationFeatureEntity(doc['entity'] as String);
      }
      count += rows.length;
      if (rows.isEmpty) break;
      cursor = rows.last.read<String>('operation_id');
    }
    final foreign = await _rows(
      "SELECT operation_id FROM private_file_operations "
      "WHERE owner_namespace=? AND phase NOT IN ('done','aborted') AND operation_id!=? "
      "AND NOT(kind='migrationAlias' AND target_object_id=? AND target_revision=?) LIMIT 1",
      [
        owner.namespace,
        id,
        root.read<String>('target_object_id'),
        root.read<int>('target_revision'),
      ],
    );
    owner.requireClosedMaintenance();
    if (count != capture.count || foreign.isNotEmpty) {
      throw StateError('Alias group journals disagree');
    }
  }

  Future<PrivateFilePendingOperation> _recoverMigrationGroupRoot(
    QueryRow root,
  ) async {
    await _validateMigrationGroupJournal(root);
    owner.requireClosedMaintenance();
    final id = root.read<String>('operation_id');
    await _recoverProducerLeases(root);
    owner.requireClosedMaintenance();
    await _update(
      'UPDATE private_file_operations SET process_nonce=?,graph_generation=? '
      "WHERE owner_namespace=? AND (operation_id=? OR (kind='migrationAlias' "
      "AND CASE WHEN json_valid(expected_references_json) THEN json_extract(expected_references_json,'\$.group')=? ELSE 0 END))",
      [owner.processNonce, owner.generation, owner.namespace, id, id],
    );
    owner.requireClosedMaintenance();
    return PrivateFilePendingOperation(id, root.read<String>('phase'));
  }

  /// Root keyset inventory is bounded too. Recovery still requires its exact
  /// durable bootstrap, never adoption based on a prefix or journal age.
  Future<List<PrivateFilePendingOperation>> recoverMigrationGroups({
    String afterOperationId = '',
    int limit = 128,
  }) => _run(() async {
    owner.requireClosedMaintenance();
    if (limit < 1 || limit > 128) throw ArgumentError('Invalid recovery limit');
    if (afterOperationId.isNotEmpty) _id(afterOperationId);
    final rows = await _rows(
      "SELECT * FROM private_file_operations WHERE owner_namespace=? "
      "AND kind='migrationGroup' AND phase NOT IN ('done','aborted') AND operation_id>? "
      'ORDER BY operation_id LIMIT ?',
      [owner.namespace, afterOperationId, limit],
    );
    owner.requireClosedMaintenance();
    final ids = _bootstrapIds(await _readBootstrap());
    owner.requireClosedMaintenance();
    final result = <PrivateFilePendingOperation>[];
    for (final row in rows) {
      if (ids.length != 1 || ids.single != row.read<String>('operation_id')) {
        throw StateError('Alias root bootstrap missing');
      }
      result.add(await _recoverMigrationGroupRoot(row));
      owner.requireClosedMaintenance();
    }
    return result;
  });

  /// Dispatches only an exact owned SQL operation, never a filename or prefix.
  Future<bool> isMigrationGroup(String id) => _run(() async {
    final row = await _operation(id);
    return row.read<String>('kind') == 'migrationGroup';
  });

  /// Reports the strict persisted root capture state under maintenance.
  Future<bool> isGroupCaptureSealed(String id) => _run(
    () async => _MigrationCapture.decode(
      (await _group(id)).read<String>('expected_references_json'),
    ).sealed,
  );

  /// Preserves failed acquisition and its bootstrap for exact recovery.
  Future<void> recordMigrationFailure(String id, String code) => _run(() async {
    await _group(id);
    await _update(
      'UPDATE private_file_operations SET failure_code=? WHERE owner_namespace=? '
      'AND operation_id=? AND process_nonce=? AND graph_generation=?',
      [code, owner.namespace, id, owner.processNonce, owner.generation],
    );
    owner.requireClosedMaintenance();
  });

  /// Expected logical digest from the encrypted root journal.
  Future<String> legacyGroupFingerprint(String id) =>
      _run(() async => (await _group(id)).read<String>('source_fingerprint'));

  /// Original locator from the exact root, never an arbitrary cleanup path.
  Future<String> legacyGroupSource(String id) =>
      _run(() async => (await _group(id)).read<String>('source_locator'));
}

// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import '../errors/exceptions.dart';
import '../local_data/local_data_identity.dart';

/// Privacy-safe failure from the private-file codec seam.
///
/// The taxonomy travels as a stable [AppErrorCode]; the message is the code
/// itself so no key material, plaintext, object path or identifier can leak
/// into a log line or a crash report.
final class PrivateFileException with LoggableError implements Exception {
  const PrivateFileException(this.errorCode);

  @override
  final String errorCode;

  @override
  String toString() => 'PrivateFileException: $errorCode';
}

/// Expected immutable identity from the encrypted manifest, never an untrusted
/// envelope header. Display names, MIME types and paths remain manifest data.
final class PrivateFileBinding {
  PrivateFileBinding({
    required this.owner,
    required this.objectId,
    required this.revision,
    required this.logicalLength,
  }) {
    if (!_objectIdPattern.hasMatch(objectId) ||
        revision < 0 ||
        logicalLength < 0 ||
        logicalLength > maximumLength) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  static final _objectIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

  /// Format limit leaves a nonce index for the authenticated terminal record.
  static const maximumLength = 0xfffffffe * 256 * 1024;
  final LocalDataIdentity owner;
  final String objectId;
  final int revision;
  final int logicalLength;

  /// Guest has a dedicated key and namespace; it never borrows an account key.
  String get ownerNamespace => owner.isGuest ? 'guest' : owner.namespace!;
}

/// Proof returned only after every record and the terminal digest authenticate.
/// Hashes belong in the encrypted manifest and must not be logged as file IDs.
final class PrivateFileProof {
  const PrivateFileProof({
    required this.logicalSha256,
    required this.ciphertextSha256,
    required this.ciphertextLength,
  });
  final String logicalSha256;
  final String ciphertextSha256;
  final int ciphertextLength;
}

/// An immutable, fully verified read owned until [close] actually settles.
/// The durable planned consumer fences verification; no verified read is
/// published until the full envelope and manifest proof authenticate.
/// [read] is single-subscription and retains bounded authenticated records.
/// Terminal replay mutation can fail after an already delivered valid prefix;
/// callers must observe stream completion. Close cancels and joins actual work.
abstract interface class PrivateFileVerifiedRead {
  Stream<List<int>> read();
  Future<void> close();
}

/// Exact SQL authority supplied to the native consumer. After acquiring the
/// slot it must re-read this tuple and the active lease/immutable target before
/// opening the path. Cached approval or the parent process's survival is not a
/// substitute. The tuple contains no encryption key or user content.
final class PrivateFileConsumerAuthority {
  const PrivateFileConsumerAuthority({
    required this.ownerNamespace,
    required this.operationId,
    required this.leaseId,
    required this.processNonce,
    required this.graphGeneration,
    required this.objectId,
    required this.revision,
    required this.logicalLength,
  });
  final String ownerNamespace;
  final String operationId;
  final String leaseId;
  final String processNonce;
  final int graphGeneration;
  final String objectId;
  final int revision;
  final int logicalLength;
}

/// Native path admission delivered only after candidate authentication and
/// actual flush/close. The consumer must acquire [ownershipLockPath] using the
/// descriptor-owned protocol BEFORE opening [plaintextPath], and retain that
/// lock through every native reader. After lock acquisition it validates the
/// original [authority] against the current encrypted manifest and checks the
/// exact immutable regular path; missing/stale rows or paths refuse admission,
/// never recreate plaintext. A lock failure refuses path admission.
/// Native platform adapters remain inactive until that behavior is qualified.
final class PrivateFileConsumerPath {
  const PrivateFileConsumerPath({
    required this.plaintextPath,
    required this.ownershipLockPath,
    required this.authority,
  });
  final String plaintextPath;
  final String ownershipLockPath;
  final PrivateFileConsumerAuthority authority;
}

/// Prepared native session. [start] must join actual startup, including failure;
/// [settled] proves all native handles and ownership locks have retired.
/// [stopAndJoin] must stop/join startup and every native descendant. A timeout,
/// callback return, widget disposal or PID age cannot substitute for settlement.
abstract interface class PrivateFileConsumerSession {
  Future<void> start(PrivateFileConsumerPath path);
  Future<void> get settled;
  Future<void> stopAndJoin();
}

/// No public path escapes before an owned native session is registered. A path
/// lease accepts one session and holds its plaintext until actual settlement.
abstract interface class PrivateFileVerifiedPath {
  Future<void> consume(PrivateFileConsumerSession session);
  Future<void> close();
}

/// Inactive manifest-backed store boundary. The engine has no live provider
/// registration or activated feature/platform consumer.
abstract interface class PrivateFileStore {
  Future<PrivateFileProof> put(
    PrivateFileBinding binding,
    Stream<List<int>> source,
  );
  Future<PrivateFileVerifiedRead> readVerified(PrivateFileBinding binding);
  Future<PrivateFileVerifiedPath> readPathVerified(
    PrivateFileBinding binding, {
    required int maximumPlaintextBytes,
  });

  /// Resolves the exact current reference/feature and authenticates its content.
  Future<PrivateFileVerifiedRead> readLocatorVerified(String locator);

  /// Resolves current reference authority before admitting an owned path lease.
  Future<PrivateFileVerifiedPath> readLocatorPathVerified(
    String locator, {
    required int maximumPlaintextBytes,
  });

  /// Captures one existing feature row; this never authorizes feature insertion.
  Future<PrivateFilePublicationExpectation> capturePublication({
    required String referenceId,
    required PrivateFileLegacyFeature feature,
    required int entityId,
  });

  /// Writes authenticated pending ciphertext without changing the feature row.
  Future<PrivateFilePreparedPublication> preparePublication(
    PrivateFileBinding binding,
    Stream<List<int>> source, {
    required PrivateFilePublicationExpectation expectation,
  });

  /// Captures exact logical absence or a scoped current workspace head.
  Future<PrivateWorkspacePublicationExpectation> captureWorkspacePublication(
    PrivateWorkspaceWrite request,
  );

  /// Prepares authenticated bytes for one atomic head-and-revision publication.
  Future<PrivateWorkspacePreparedPublication> prepareWorkspacePublication(
    PrivateFileBinding binding,
    Stream<List<int>> source, {
    required PrivateWorkspacePublicationExpectation expectation,
    String? authoredText,
    void Function()? checkCurrent,
  });

  /// Captures an original database/bootstrap pair for a workspace adapter.
  /// Foreign objects or an old generation cannot mint read authority.
  PrivateWorkspaceSnapshotReader bindWorkspaceReader({
    required Object database,
    required Object secureStorage,
  });

  /// Returns one scoped immutable revision only after authentication and close.
  Future<PrivateWorkspaceByteSnapshot> readWorkspaceSnapshot(
    PrivateWorkspaceReadSelection selection, {
    int maximumBytes = 25 * 1024 * 1024,
    void Function()? checkCurrent,
  });

  Future<void> remove(PrivateFileBinding binding);
  Future<void> recover(LocalDataIdentity owner);
}

/// An opaque engine-minted reader, bound to the original graph objects.
/// Each call carries the adapter's actual database reference. No native path
/// or consumer lease escapes this capability.
abstract interface class PrivateWorkspaceSnapshotReader {
  Future<PrivateWorkspaceByteSnapshot> readSnapshot(
    PrivateWorkspaceReadSelection selection, {
    required Object database,
    int maximumBytes = 25 * 1024 * 1024,
    void Function()? checkCurrent,
  });
}

/// Optional engine factory. Existing byte-store implementations need not provide
/// workspace mutation support. Only the captured original graph can mint it.
abstract interface class PrivateWorkspaceBackendFactory {
  /// Refuses foreign original graph objects and stale generations.
  PrivateWorkspaceBackend bindWorkspaceBackend({
    required Object database,
    required Object secureStorage,
  });
}

/// Engine-minted graph binding for static typed workspace mutations. It exposes
/// no paths or leases; every invocation carries the adapter's actual database.
abstract interface class PrivateWorkspaceBackend
    implements PrivateWorkspaceSnapshotReader {
  /// Joins authenticated candidate, atomic feature/reference TX and native close.
  Future<PrivateWorkspacePublicationReceipt> write(
    PrivateWorkspaceWrite request,
    List<int> bytes, {
    required Object database,
    String? authoredText,
    void Function()? checkCurrent,
  });

  /// Tombstones one exact scoped head with an immutable logical receipt.
  Future<bool> delete(
    PrivateWorkspaceReadSelection selection, {
    required Object database,
    required PrivateWorkspaceDeletion mutation,
    void Function()? checkCurrent,
  });

  /// Retires selected history with a distinct deletion-only tombstone admission.
  Future<int> forgetRevisions(
    PrivateWorkspaceReadSelection selection, {
    required Object database,
    void Function()? checkCurrent,
  });

  /// Retires the captured subtree in one transaction using bounded PK pages.
  Future<int> deleteDescendants({
    required PrivateWorkspaceScope scope,
    required int? scopeId,
    required String path,
    required Object database,
    required PrivateWorkspaceDeletion mutation,
    int? expectedCount,
    void Function()? checkCurrent,
  });
}

/// Actual workspace publication joined, but the initiating adapter lost its
/// admission before observing a success. This never asserts rollback.
final class PrivateWorkspaceCommitUncertain implements Exception {
  const PrivateWorkspaceCommitUncertain();
  @override
  String toString() => 'Private workspace publication outcome is unavailable';
}

/// Static edit metadata, never account or file authority. The captured backend
/// determines the actual row and pending-sync version within its owning TX.
final class PrivateWorkspaceDeletion {
  PrivateWorkspaceDeletion({required this.actor, required this.changedAt}) {
    if (changedAt.millisecondsSinceEpoch < 0) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  /// The captured initiating actor, retained by the durable mutation receipt.
  final PrivateWorkspaceActor actor;

  /// Original mutation time; async paging does not replace it with a new time.
  final DateTime changedAt;

  /// Exact SQLite timestamp precision used by workspace sync metadata.
  int get epochSeconds => changedAt.millisecondsSinceEpoch ~/ 1000;
}

/// Bounded keyset capture receipt. It carries no feature rows or alias array.
final class PrivateFileMigrationPage {
  const PrivateFileMigrationPage({
    required this.captured,
    required this.cursor,
    required this.complete,
  });
  final int captured;
  final String? cursor;
  final bool complete;
}

/// Static allowlist for the inactive alias journal. Application adapters must
/// explicitly qualify each corresponding writer and consumer before activation.
enum PrivateFileLegacyFeature {
  attachmentBody,
  attachmentThumbnail,
  workspaceHead,
  workspaceRevision,
  projectHead,
  projectRevision,
  agentHead,
  agentRevision,
}

/// A reference-only locator. Parsing grants no filesystem or account authority.
/// Reserved malformed/future tags fail closed before any native path fallback.
final class PrivateFileLocator {
  PrivateFileLocator._(this.referenceId);
  final String referenceId;
  static final _reference = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static final _tag = RegExp(r'^private-file:v1:([A-Za-z0-9_-]{1,128})$');

  /// Creates a canonical tag from an exact bounded opaque reference ID.
  factory PrivateFileLocator.fromReferenceId(String referenceId) {
    final match = _reference.firstMatch(referenceId);
    if (match == null || match.end != referenceId.length) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    return PrivateFileLocator._(referenceId);
  }

  /// Accepts only the exact current scheme/version, with no path fallback.
  factory PrivateFileLocator.parse(String value) {
    final match = _tag.firstMatch(value);
    if (match == null || match.end != value.length) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    return PrivateFileLocator._(match.group(1)!);
  }

  /// Null means only that this is not a reserved private tag. A caller still
  /// needs its separate legacy reference/root authorization before opening it.
  static PrivateFileLocator? parseIfPrivate(String value) {
    if (!value.trimLeft().toLowerCase().startsWith('private-file')) {
      return null;
    }
    return PrivateFileLocator.parse(value);
  }

  String get value => 'private-file:v1:$referenceId';
}

/// Opaque captured original feature/reference/object tuple, minted by the
/// bound manifest. A different store/owner or a caller implementation refuses.
abstract interface class PrivateFilePublicationExpectation {
  String get referenceId;
  PrivateFileLegacyFeature get feature;
  int get entityId;
}

/// A joined committed receipt. It is returned after the actual owning database
/// transaction and includes the exact row versions, never a callback boolean.
abstract interface class PrivateFilePublicationReceipt {
  String get locator;
  int get referenceVersion;
  int get featureVersion;
  int get revision;
}

/// Authenticated ciphertext stays private pending actual feature/ref CAS.
/// Close joins preparation/publication, then retires only proven-unpublished
/// bytes. Unknown native or commit settlement retains durable ownership debt.
abstract interface class PrivateFilePreparedPublication {
  String get locator;
  PrivateFileProof get proof;

  /// Publishes one typed replacement CAS and joins actual journal cleanup.
  /// The feature adapter supplies its explicit next version/revision policy.
  Future<PrivateFilePublicationReceipt> publish({
    required int featureVersion,
    required int revision,
    required bool deleted,
  });
  Future<void> close();
}

/// Static workspace policy at the storage boundary, without feature imports.
enum PrivateWorkspaceScope { home, project, chat }

/// Existing workspace content classification; ciphertext filenames never classify content.
enum PrivateWorkspaceKind { document, image, data, artifact, binary }

/// Existing write origins; background review maps to the stored review origin.
enum PrivateWorkspaceActor {
  user,
  agent,
  curator,
  backgroundReview,
  migration,
  sync,
}

bool _validWorkspaceLocation(
  PrivateWorkspaceScope scope,
  int? scopeId,
  String path,
) =>
    (scope == PrivateWorkspaceScope.home
        ? scopeId == null
        : scopeId != null && scopeId > 0) &&
    path.isNotEmpty &&
    path.length <= 1024 &&
    !path.startsWith('/') &&
    !path.endsWith('/') &&
    !path.contains('\\') &&
    !path.runes.any((rune) => rune < 32 || (rune >= 127 && rune <= 159)) &&
    !path
        .split('/')
        .any(
          (part) =>
              part.isEmpty ||
              part == '.' ||
              part == '..' ||
              utf8.encode(part).length > 255,
        ) &&
    path.split('/').last.length <= 255;

/// Static scoped selection. A historical revision is an explicit request;
/// stale current UUID/revision expectations never imply historical authority.
final class PrivateWorkspaceReadSelection {
  PrivateWorkspaceReadSelection({
    required this.scope,
    this.scopeId,
    required this.path,
    this.expectedFileUuid,
    this.expectedCurrentRevision,
    this.historicalRevision,
  }) {
    final uuid = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    );
    if (!_validWorkspaceLocation(scope, scopeId, path) ||
        (expectedFileUuid != null &&
            (expectedFileUuid!.length != 36 ||
                !uuid.hasMatch(expectedFileUuid!))) ||
        (expectedCurrentRevision != null && expectedCurrentRevision! < 1) ||
        (historicalRevision != null && historicalRevision! < 1)) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }
  final PrivateWorkspaceScope scope;
  final int? scopeId;
  final String path;
  final String? expectedFileUuid;
  final int? expectedCurrentRevision;
  final int? historicalRevision;
}

/// Selected feature metadata, bound to the authenticated immutable object.
final class PrivateWorkspaceSnapshotMetadata {
  const PrivateWorkspaceSnapshotMetadata({
    required this.fileUuid,
    required this.scope,
    required this.scopeId,
    required this.path,
    required this.kind,
    required this.mimeType,
    required this.revision,
    required this.currentRevision,
    required this.sizeBytes,
    required this.contentHash,
    required this.updatedAtSeconds,
    required this.writer,
  });
  final String fileUuid;
  final PrivateWorkspaceScope scope;
  final int? scopeId;
  final String path;

  /// Current head classification at capture; historical MIME comes from the
  /// selected immutable revision, whose schema has no separate kind column.
  final PrivateWorkspaceKind kind;
  final String? mimeType;
  final int revision;
  final int currentRevision;
  final int sizeBytes;
  final String contentHash;
  final int updatedAtSeconds;
  final String writer;
}

/// A settled bounded byte value. Copies isolate the stored snapshot from both
/// its producer and callers, including writes through a typed-data buffer view.
final class PrivateWorkspaceByteSnapshot {
  PrivateWorkspaceByteSnapshot(this.metadata, List<int> bytes)
    : _bytes = Uint8List.fromList(bytes).asUnmodifiableView();
  final PrivateWorkspaceSnapshotMetadata metadata;
  final Uint8List _bytes;
  Uint8List get bytes => _bytes;
}

/// Explicit bounded metadata and optimistic expectations for one workspace write.
/// Neither this DTO nor its UUID grants publication authority.
final class PrivateWorkspaceWrite {
  PrivateWorkspaceWrite({
    required this.scope,
    this.scopeId,
    required this.fileUuid,
    required this.path,
    required this.mimeType,
    required this.kind,
    required this.actor,
    this.originRunId,
    this.requiresAbsent = false,
    this.expectedRevision,
    this.expectedFileUuid,
  }) {
    final uuid = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    );
    if (!uuid.hasMatch(fileUuid) ||
        fileUuid.length != 36 ||
        (expectedFileUuid != null &&
            (!uuid.hasMatch(expectedFileUuid!) ||
                expectedFileUuid!.length != 36)) ||
        !_validWorkspaceLocation(scope, scopeId, path) ||
        mimeType.isEmpty ||
        mimeType.length > 127 ||
        mimeType.contains('\r') ||
        mimeType.contains('\n') ||
        (originRunId != null && originRunId! < 1) ||
        (expectedRevision != null && expectedRevision! < 1) ||
        (requiresAbsent &&
            (expectedRevision != null || expectedFileUuid != null))) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }
  final PrivateWorkspaceScope scope;
  final int? scopeId;
  final String fileUuid;
  final String path;
  final String mimeType;
  final PrivateWorkspaceKind kind;
  final PrivateWorkspaceActor actor;
  final int? originRunId;
  final bool requiresAbsent;
  final int? expectedRevision;
  final String? expectedFileUuid;
}

/// Minted only by the exact captured manifest/graph. Caller implementations refuse.
abstract interface class PrivateWorkspacePublicationExpectation {
  String get headLocator;
  String get revisionLocator;
}

/// Receipt after the owning transaction, actual native retirement and journal join.
final class PrivateWorkspacePublicationReceipt {
  const PrivateWorkspacePublicationReceipt({
    required this.fileId,
    required this.revisionId,
    required this.fileUuid,
    required this.revision,
    required this.localRevision,
    required this.headLocator,
    required this.revisionLocator,
    required this.headReferenceVersion,
  });
  final int fileId;
  final int revisionId;
  final String fileUuid;
  final int revision;
  final int localRevision;
  final String headLocator;
  final String revisionLocator;
  final int headReferenceVersion;
}

/// Authenticated candidate retained until actual atomic workspace publication.
abstract interface class PrivateWorkspacePreparedPublication {
  PrivateFileProof get proof;
  Future<PrivateWorkspacePublicationReceipt> publish();
  Future<void> close();
}

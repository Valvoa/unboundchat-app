// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' show PlatformDispatcher, RootIsolateToken;

import 'package:path/path.dart' as p;

import '../../../core/database/database.dart';
import '../secure_storage_service.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/storage/private_file_store.dart';
import '../../../core/storage/owned_file_lock.dart';

/// An inactive process/graph owner. The caller supplies an already owned lock
/// directory; this phase creates no application storage root or live provider.
/// Locks are never stolen using PIDs, timestamps or journal age.
///
/// SINGLE-ENGINE ROOT-ISOLATE ONLY. RootIsolateToken is per engine, not a
/// process-wide mutex. No live/background/multi-engine adapter may activate this
/// seam until the complete native I/O engine has been qualified. Descriptor
/// ownership excludes cooperating engines; it does not qualify that activation.
/// The static reservation below remains an isolate-local optimization.
///
/// The root must already be private and unmodifiable by untrusted actors. Path
/// checks do not close the check/open race; native handle qualification belongs
/// to the later inactive I/O phase, before any consumer activation.
final class PrivateFileOperationOwner {
  PrivateFileOperationOwner._(
    this.identity,
    this.generation,
    this.processNonce,
    this._admission,
    this._export,
    this._handle,
    this._lockPath,
    this._requireMaintenance,
  );

  final LocalDataIdentity identity;
  final int generation;
  final String processNonce;
  final LocalDataWorkAdmissionBarrier _admission;
  final LocalDataExportOperationLease _export;
  final OwnedFileLock _handle;
  final String _lockPath;
  final void Function()? _requireMaintenance;
  static final Set<String> _openingOrOwned = {};
  final Object _operationZoneKey = Object();
  final Object _journalZoneKey = Object();
  final Set<_PrivateFileInvocation> _invocations = {};
  final Set<PrivateFileConsumerRegistration> _consumers = {};
  final Map<Object, Future<void> Function()> _nativeHandles = {};
  final Map<(String, int), Future<void>> _targetRetirements = {};
  Future<void> _journalTail = Future.value();
  Object? _settlementFailure;
  StackTrace? _settlementStack;
  bool _closing = false;
  bool _closed = false;
  Future<void>? _closeFuture;
  void Function()? _removeCloseHook;

  String get namespace => identity.isGuest ? 'guest' : identity.namespace!;
  bool get hasActiveConsumers => _consumers.isNotEmpty;
  bool get hasRetainedNativeHandles => _nativeHandles.isNotEmpty;

  /// A headless Flutter engine can have a root token but no attached view.
  static bool supportsEngine({required bool isRoot, required bool hasView}) =>
      isRoot && hasView;

  /// Single-engine foreground root-isolate use only.
  /// Admission precedes the export drain lease and OS lock. The isolate-local
  /// reservation prevents duplicate local setup. Cross-isolate exclusion comes
  /// from the descriptor-owned lock, not this reservation.
  static Future<PrivateFileOperationOwner> acquire({
    required LocalDataIdentity identity,
    required LocalDataWorkAdmissionBarrier admission,
    required LocalDataExportOperationBarrier exports,
    required Directory lockDirectory,
  }) async {
    final registration = admission.acquire(identity);
    late final int generation;
    late final LocalDataExportOperationLease export;
    try {
      generation = admission.captureGeneration(identity);
      export = exports.begin();
    } finally {
      registration.release();
    }
    return _acquireLock(
      identity: identity,
      admission: admission,
      generation: generation,
      export: export,
      lockDirectory: lockDirectory,
      requireCurrent: () => admission.requireGeneration(identity, generation),
    );
  }

  /// Acquires only inside the controller's actual serialized maintenance Zone.
  /// Closed state alone grants nothing. The caller must join [close] before
  /// returning from maintenance; an open-only barrier hook cannot own this work.
  static Future<PrivateFileOperationOwner> acquireClosedMaintenance({
    required LocalDataIdentity identity,
    required AppDatabase database,
    required SecureStorageService storage,
    required LocalDataWorkAdmissionBarrier admission,
    required LocalDataExportOperationBarrier exports,
    required Directory lockDirectory,
  }) async {
    final generation = admission.graphGeneration;
    void requireMaintenance() {
      if (!isQuiescentMaintenanceOwned(identity) ||
          !admission.isClosedGeneration(generation) ||
          database.localDataIdentity != identity ||
          storage.localDataIdentity != identity) {
        throw const PrivateFileException(
          AppErrorCode.privateFileOwnerUnavailable,
        );
      }
    }

    requireMaintenance();
    return _acquireLock(
      identity: identity,
      admission: admission,
      generation: generation,
      export: exports.begin(),
      lockDirectory: lockDirectory,
      requireCurrent: requireMaintenance,
      requireMaintenance: requireMaintenance,
    );
  }

  static Future<PrivateFileOperationOwner> _acquireLock({
    required LocalDataIdentity identity,
    required LocalDataWorkAdmissionBarrier admission,
    required int generation,
    required LocalDataExportOperationLease export,
    required Directory lockDirectory,
    required void Function() requireCurrent,
    void Function()? requireMaintenance,
  }) async {
    OwnedFileLock? handle;
    String? reserved;
    var success = false;
    var settlementUnknown = false;
    try {
      requireCurrent();
      if (!supportsEngine(
        isRoot: RootIsolateToken.instance != null,
        hasView: PlatformDispatcher.instance.views.isNotEmpty,
      )) {
        throw const PrivateFileException(
          AppErrorCode.privateFileOwnerUnavailable,
        );
      }
      final absolute = p.normalize(p.absolute(lockDirectory.path));
      final rootType = await FileSystemEntity.type(
        absolute,
        followLinks: false,
      );
      requireCurrent();
      final canonical = await lockDirectory.resolveSymbolicLinks();
      requireCurrent();
      if (rootType != FileSystemEntityType.directory || canonical != absolute) {
        throw StateError('Private file lock root is not owned');
      }
      final namespace = identity.isGuest ? 'guest' : identity.namespace!;
      final path = p.join(absolute, '$namespace.lock');
      if (!_openingOrOwned.add(path)) {
        throw StateError('Private file owner already active');
      }
      reserved = path;
      final type = await FileSystemEntity.type(path, followLinks: false);
      requireCurrent();
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw StateError('Private file lock is not a regular file');
      }
      handle = await OwnedFileLock.tryAcquire(
        File(path),
        isCurrent: () {
          requireCurrent();
          return true;
        },
      );
      requireCurrent();
      if (handle == null) {
        throw StateError('Private file owner already active');
      }
      requireCurrent();
      final random = Random.secure();
      final nonce = List.generate(
        32,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final owner = PrivateFileOperationOwner._(
        identity,
        generation,
        nonce,
        admission,
        export,
        handle,
        path,
        requireMaintenance,
      );
      if (requireMaintenance == null) {
        owner._removeCloseHook = admission.addCloseHook(owner.close);
      }
      success = true;
      return owner;
    } on OwnedFileLockSettlementUnknown {
      settlementUnknown = true;
      rethrow;
    } on OwnedFileLockCancelled {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    } on StateError {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    } finally {
      if (!success && !settlementUnknown) {
        // If closing fails, retain the reservation and drain lease: ownership
        // is uncertain and must not be advertised as available.
        await handle?.close();
        if (reserved != null) _openingOrOwned.remove(reserved);
        export.release();
      }
    }
  }

  /// An admitted continuation may settle after admission closes. The barrier
  /// increments its generation at close entry, so querying it here would abort
  /// the very work the close hook must join. Only this owner's active invocation
  /// token grants that continuation; escaped, returned tokens never grant work.
  void requireCurrent() {
    final invocation = Zone.current[_operationZoneKey];
    if (_closed ||
        _settlementFailure != null ||
        (invocation is _PrivateFileInvocation && !invocation.accepting)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    // A retained token cannot extend the controller's retired maintenance Zone.
    // Physical cleanup still joins through close; it never admits new work.
    _requireMaintenance?.call();
    if (invocation is _PrivateFileInvocation) return;
    if (_closing) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    if (_requireMaintenance == null) {
      _admission.requireGeneration(identity, generation);
    }
  }

  /// New publication authority always checks the actual original generation,
  /// even inside a retained invocation. Retained tokens only grant settlement
  /// and cleanup after closing; they cannot publish a new reference or writer.
  void requirePublicationAdmission() {
    if (_closed || _closing || _settlementFailure != null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    _requireMaintenance?.call();
    if (_requireMaintenance == null) {
      _admission.requireGeneration(identity, generation);
    }
  }

  /// Internal fixed ciphertext target under the originally owned canonical root.
  /// Neither a caller path nor a retained continuation grants a newer graph.
  void requireRetirementTarget(File target, PrivateFileBinding binding) {
    requireAdmitted();
    requirePublicationAdmission();
    final expected = p.join(
      p.dirname(_lockPath),
      '${binding.ownerNamespace}.${binding.objectId}.${binding.revision}.ucpf',
    );
    if (binding.owner != identity || target.path != expected) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
  }

  /// Migration is never ordinary open-graph work, even under a retained token.
  void requireClosedMaintenance() {
    if (_requireMaintenance == null) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    requireCurrent();
  }

  /// Internal native work must be part of a complete admitted invocation.
  /// A current foreground owner alone does not register an asynchronous call.
  void requireAdmitted() {
    requireCurrent();
    if (Zone.current[_operationZoneKey] is! _PrivateFileInvocation) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
  }

  /// Retains an actual opened handle beyond an invocation's return. The caller
  /// removes it only after positively observed native close. Owner close joins
  /// every retained handle, including one a caller forgot to close explicitly.
  void Function() registerNativeHandle(Future<void> Function() close) {
    requireAdmitted();
    final key = Object();
    _nativeHandles[key] = close;
    return () => _nativeHandles.remove(key);
  }

  /// Transfers a bounded consumer lifetime before a verified read returns.
  /// This registration is independent of the preparing invocation: making it a
  /// child would prevent readVerified from returning to its eventual consumer.
  PrivateFileConsumerRegistration retainConsumer({
    required Future<void> Function() stopAndJoin,
    PrivateFileBinding? binding,
  }) {
    requireAdmitted();
    if (_closing ||
        _consumers.length >= 8 ||
        (binding != null &&
            (binding.owner != identity ||
                _targetRetirements.containsKey((
                  binding.objectId,
                  binding.revision,
                ))))) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final invocation = _PrivateFileInvocation();
    _invocations.add(invocation);
    final consumer = PrivateFileConsumerRegistration._(
      this,
      invocation,
      stopAndJoin,
      binding,
    );
    _consumers.add(consumer);
    return consumer;
  }

  /// Joins only consumers of the exact immutable target. A registration without
  /// a target is unknown ownership and cannot be guessed unrelated. This fences
  /// new target lifetimes before requesting close; SQL still proves all global
  /// references and target leases before a caller may unlink anything.
  Future<void> joinTargetConsumers(PrivateFileBinding binding) {
    requirePublicationAdmission();
    if (binding.owner != identity) {
      throw const PrivateFileException(AppErrorCode.privateFileBindingInvalid);
    }
    final key = (binding.objectId, binding.revision);
    if (_targetRetirements.isNotEmpty && !_targetRetirements.containsKey(key)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    final existing = _targetRetirements[key];
    if (existing != null) return existing;
    late final Future<void> retirement;
    retirement =
        runOperation(() async {
          final consumers = _consumers.toList();
          if (consumers.any(
            (c) =>
                c.binding == null ||
                (c.binding!.objectId == binding.objectId &&
                    c.binding!.revision == binding.revision &&
                    c.binding!.logicalLength != binding.logicalLength),
          )) {
            throw const PrivateFileException(
              AppErrorCode.privateFileOwnerUnavailable,
            );
          }
          await Future.wait([
            for (final consumer in consumers)
              if (consumer.binding!.objectId == binding.objectId &&
                  consumer.binding!.revision == binding.revision)
                consumer._revoke(),
          ]);
          requirePublicationAdmission();
        }).then((_) {
          // Keep failed/unknown ownership strong. Successful joins do not retain
          // one map entry for every historical object; SQL deletePending still
          // refuses fresh target read admission. Every caller shares this future.
          if (identical(_targetRetirements[key], retirement)) {
            _targetRetirements.remove(key);
          }
        });
    _targetRetirements[key] = retirement;
    return retirement;
  }

  /// Registers the whole call before its first key/native/crypto/SQL await.
  /// Reentrant calls receive a child token and are joined even if their caller
  /// accidentally does not await them. A returned invocation cannot admit more
  /// children through a Zone captured by an escaped timer or future.
  Future<T> runOperation<T>(Future<T> Function() action) async {
    requireCurrent();
    final parent = Zone.current[_operationZoneKey];
    final invocation = _PrivateFileInvocation();
    _invocations.add(invocation);
    if (parent is _PrivateFileInvocation) parent.children.add(invocation);
    try {
      return await runZoned(
        action,
        zoneValues: {_operationZoneKey: invocation},
      );
    } finally {
      invocation.accepting = false;
      await Future.wait(
        invocation.children.map((child) => child.settled.future),
      );
      _invocations.remove(invocation);
      invocation.settled.complete();
      if (parent is _PrivateFileInvocation) parent.children.remove(invocation);
    }
  }

  /// Serializes SQL independently of complete native operations. Reentry into
  /// the currently executing SQL segment is allowed, never queued behind itself.
  /// A captured segment which has returned is refused rather than reused.
  Future<T> runJournal<T>(Future<T> Function() action) =>
      runOperation(() async {
        final inherited = Zone.current[_journalZoneKey];
        if (inherited is _PrivateFileJournal) {
          if (!inherited.active) {
            throw const PrivateFileException(
              AppErrorCode.privateFileOwnerUnavailable,
            );
          }
          return await action();
        }
        final previous = _journalTail;
        final done = Completer<void>();
        _journalTail = done.future;
        await previous;
        final segment = _PrivateFileJournal();
        try {
          requireCurrent();
          // The SQL segment itself joins reentrant children before releasing
          // its queue position. A returned action is not child settlement.
          return await runZoned(
            () => runOperation(action),
            zoneValues: {_journalZoneKey: segment},
          );
        } finally {
          segment.active = false;
          done.complete();
        }
      });

  /// Compatibility entrypoint for existing callers of the journal queue.
  Future<T> run<T>(Future<T> Function() action) => runJournal(action);

  /// Unknown native close is a failed ownership obligation, not a release.
  /// Keep the export lease, static reservation and OS owner until process exit.
  /// The failed close future reports this debt without retrying a raw descriptor.
  void retainSettlementFailure(Object error, StackTrace stackTrace) {
    _settlementFailure ??= error;
    _settlementStack ??= stackTrace;
  }

  /// Waits for actual work settlement; no timeout releases this ownership.
  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    _closing = true;
    Object? joinFailure;
    StackTrace? joinStack;
    try {
      await Future.wait(
        _consumers.toList().map((consumer) => consumer._revoke()),
      );
    } catch (error, stackTrace) {
      joinFailure = error;
      joinStack = stackTrace;
    }
    // Existing descendants can register more descendants while settling. Their
    // parent only completes after joining them; new independent roots are denied.
    while (_invocations.isNotEmpty) {
      await Future.wait(_invocations.map((call) => call.settled.future));
    }
    try {
      await Future.wait(_nativeHandles.values.toList().map((close) => close()));
    } catch (error, stackTrace) {
      joinFailure ??= error;
      joinStack ??= stackTrace;
    }
    if (_settlementFailure case final failure?) {
      Error.throwWithStackTrace(failure, _settlementStack!);
    }
    if (joinFailure case final failure?) {
      Error.throwWithStackTrace(failure, joinStack!);
    }
    await _journalTail;
    await _handle.close();
    _closed = true;
    _removeCloseHook?.call();
    _removeCloseHook = null;
    _openingOrOwned.remove(_lockPath);
    _export.release();
  }
}

final class _PrivateFileInvocation {
  bool accepting = true;
  final Set<_PrivateFileInvocation> children = {};
  final Completer<void> settled = Completer<void>();
}

final class _PrivateFileJournal {
  bool active = true;
}

/// Internal retained read/path lifetime. The consumer may start work until
/// revoked; close cleanup runs under its retained token and joins every child.
/// Actual native or SQL close failure retains the owner debt, not a release.
final class PrivateFileConsumerRegistration {
  PrivateFileConsumerRegistration._(
    this._owner,
    this._invocation,
    this._stopAndJoin,
    this.binding,
  );
  final PrivateFileOperationOwner _owner;
  final _PrivateFileInvocation _invocation;
  final Future<void> Function() _stopAndJoin;
  final PrivateFileBinding? binding;
  bool _revoked = false;
  Future<void>? _settling;
  bool get isRevoked => _revoked;

  Future<T> run<T>(Future<T> Function() action) {
    if (_revoked || !_invocation.accepting) {
      throw const PrivateFileException(
        AppErrorCode.privateFileOwnerUnavailable,
      );
    }
    return runZoned(
      () => _owner.runOperation(action),
      zoneValues: {_owner._operationZoneKey: _invocation},
    );
  }

  Future<void> _revoke() async {
    _revoked = true;
    try {
      await Future.sync(_stopAndJoin);
      if (_settling case final settling?) await settling;
      if (_invocation.accepting) {
        throw const PrivateFileException(
          AppErrorCode.privateFileOwnerUnavailable,
        );
      }
    } catch (error, stackTrace) {
      if (_settling == null) {
        await settle(() => Future.error(error, stackTrace));
      }
      _owner.retainSettlementFailure(error, stackTrace);
      rethrow;
    }
  }

  /// Call only after asking the actual subscriber/native session to stop. The
  /// action joins that work and closes its native/SQL leases before retirement.
  Future<void> settle(Future<void> Function() action) =>
      _settling ??= _settle(action);

  Future<void> _settle(Future<void> Function() action) async {
    _revoked = true;
    try {
      await runZoned(
        () => _owner.runOperation(action),
        zoneValues: {_owner._operationZoneKey: _invocation},
      );
    } catch (error, stackTrace) {
      _owner.retainSettlementFailure(error, stackTrace);
      rethrow;
    } finally {
      _invocation.accepting = false;
      await Future.wait(
        _invocation.children.map((child) => child.settled.future),
      );
      _owner._consumers.remove(this);
      _owner._invocations.remove(_invocation);
      _invocation.settled.complete();
    }
  }
}

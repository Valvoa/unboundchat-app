// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart' as test_pkg show group;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import '../../../../helpers/test_database.dart';

const first = '00000000-0000-4000-8000-000000000008';
const second = '00000000-0000-4000-8000-00000000002d';
int stripe(String value) {
  final b = sha256.convert(value.codeUnits).bytes;
  return ((b[0] << 8) | b[1]) % 4096;
}

class Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

// Empty group names keep every test's full name unchanged. The outer group's
// 2 minute bound covers only the shared probe server's setUpAll/tearDownAll;
// the inner group pins every test, setUp and tearDown back to the 30 s bound
// the custody window below assumes.
void main() => test_pkg.group(
  '',
  timeout: const Timeout(Duration(minutes: 2)),
  () {
    // The probe VM cold start is paid once here, not inside a test's window.
    setUpAll(() async {
      final server = await _ProbeServer.start();
      _probeServer = server;
      final scratch = await Directory.systemTemp.createTemp('stripe-warmup-');
      try {
        // Warm the child's first acquisition (it spawns an isolate) too.
        expect(await server.probe(File(p.join(scratch.path, 'warm.lock'))), 0);
      } finally {
        await scratch.delete(recursive: true);
      }
    });
    tearDownAll(() async {
      final server = _probeServer;
      _probeServer = null;
      await server?.close();
    });
    test_pkg.group(
      '',
      timeout: const Timeout(Duration(seconds: 30)),
      _stripeCases,
    );
  },
);

void _stripeCases() {
  setUp(OwnedFileLock.reattachEngine);
  tearDown(OwnedFileLock.reattachEngine);
  test('same-stripe native project and mirror publish atomically', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final custody = _StripeCustody();
    addTearDown(custody.close);
    final root = await custody.createRoot();
    final prior = PathProviderPlatform.instance;
    PathProviderPlatform.instance = Paths(root);
    AppDirectories.clearCache();
    custody.restore = () {
      PathProviderPlatform.instance = prior;
      AppDirectories.clearCache();
    };
    final db = createTestDatabase();
    custody.database = db;
    final ids = [first, second].iterator;
    final storage = WorkspaceStoragePaths(
      Directory(p.join(root.path, 'workspace')),
      publicationStageUuid: () {
        expect(ids.moveNext(), isTrue);
        return ids.current;
      },
    );
    final repo = ProjectRepository(db, workspaceStorage: () async => storage);
    final project = await repo.createProject(name: 'Synthetic');
    expect(first, isNot(second));
    expect(stripe(first), stripe(second));
    final file = await custody.observe(
      repo.writeBinaryFile(
        projectId: project.id,
        fileName: 'screen.jpg',
        bytes: [0xff, 0xd8, 0xff, 0xd9],
        mimeType: 'image/jpeg',
      ),
    );
    expect(file.currentRevision, 1);
    expect(await db.select(db.projectFiles).get(), hasLength(1));
    expect(await db.select(db.workspaceFiles).get(), hasLength(1));
    expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
  });
  test(
    'concurrent stripe acquisition retains native exclusion until last lease',
    () async {
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      var next = 0;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => [first, second][next++ % 2],
      );
      storage.bindPublicationDatabase(db);
      final writes = await Future.wait([
        custody.publication(
          storage,
          storage.writeOwnedUnique(
            'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            Uint8List.fromList([1]),
          ),
        ),
        custody.publication(
          storage,
          storage.writeOwnedUnique(
            'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
            Uint8List.fromList([2]),
          ),
        ),
      ]);
      final lock = File(
        '${storage.root.path}.publication-locks/${stripe(first)}.lock',
      );
      Future<int> probe() => custody.probe(lock);
      expect(await probe(), 73);
      final other = WorkspaceStoragePaths(
        storage.root,
        publicationStageUuid: () => second,
      )..bindPublicationDatabase(db);
      await expectLater(
        custody.publication(
          other,
          other.writeOwnedUnique(
            'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
            Uint8List.fromList([3]),
          ),
        ),
        throwsA(isA<WorkspacePublicationBusy>()),
      );
      await custody.reject(storage, writes[0]);
      expect(await probe(), 73);
      await custody.reject(storage, writes[1]);
      expect(await probe(), 0);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(await lock.exists(), isTrue);
      // Confirm a settled slot admits another sequential publication.
      final again = await custody.publication(
        other,
        other.writeOwnedUnique(
          'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
          Uint8List.fromList([3]),
        ),
      );
      await custody.reject(other, again);
      expect(await probe(), 0);
    },
  );
  test(
    'unknown last lease close quarantines acquisition and repeated refusal',
    () async {
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      OwnedFileLock? retained;
      custody.syntheticCloseFailure = true;
      var injectUnknown = true;
      custody.releaseHeld.add(() {
        injectUnknown = false;
      });
      var closes = 0;
      var next = 0;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => [first, second][next++ % 2],
        publicationCloser: (lock) async {
          retained = lock;
          custody.nativeLocks.add(lock);
          closes++;
          if (injectUnknown) throw OwnedFileLockSettlementUnknown(5);
          await lock.close();
        },
      );
      storage.bindPublicationDatabase(db);
      final a = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          Uint8List.fromList([1]),
        ),
      );
      final b = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
          Uint8List.fromList([2]),
        ),
      );
      await custody.reject(storage, a);
      expect(closes, 0);
      await expectLater(
        custody.reject(storage, b),
        throwsA(isA<OwnedFileLockSettlementUnknown>()),
      );
      await expectLater(
        custody.observe(storage.finishPublication(b)),
        throwsA(isA<OwnedFileLockSettlementUnknown>()),
      );
      expect(closes, 2);
      expect(OwnedFileLock.detachEngine(), isEmpty);
      await expectLater(
        custody.publication(
          storage,
          storage.writeOwnedUnique(
            'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
            Uint8List.fromList([3]),
          ),
        ),
        throwsA(isA<WorkspacePublicationBusy>()),
      );
      expect(closes, 2);
      expect(
        await db.select(db.workspacePublicationStages).get(),
        hasLength(1),
      );
      final lock = File(
        '${storage.root.path}.publication-locks/${stripe(first)}.lock',
      );
      expect(await custody.lock(OwnedFileLock.tryAcquire(lock)), isNull);
      // This synthetic hook failed before actual close. Test alone owns this
      // retained descriptor and explicitly settles it; native close is memoized.
      await custody.observe(retained!.close());
    },
  );
  test(
    'last close in flight refuses new retention and joins cleanup',
    () async {
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      final entered = Completer<void>();
      final release = Completer<void>();
      custody.releaseHeld.add(() {
        if (!release.isCompleted) release.complete();
      });
      var closes = 0;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => first,
        publicationCloser: (lock) async {
          custody.nativeLocks.add(lock);
          closes++;
          entered.complete();
          await release.future;
          await lock.close();
        },
      );
      storage.bindPublicationDatabase(db);
      final locator = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          Uint8List.fromList([1]),
        ),
      );
      final cleanup = custody.reject(storage, locator);
      await entered.future;
      final joined = custody.observe(storage.finishPublication(locator));
      await expectLater(
        custody.publication(
          storage,
          storage.writeOwnedUnique(
            'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
            Uint8List.fromList([2]),
          ),
        ),
        throwsA(isA<WorkspacePublicationBusy>()),
      );
      expect(closes, 1);
      release.complete();
      await Future.wait([cleanup, joined]);
      expect(closes, 1);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      final lock = await custody.lock(
        OwnedFileLock.tryAcquire(
          File('${storage.root.path}.publication-locks/${stripe(first)}.lock'),
        ),
      );
      expect(lock, isNotNull);
      await custody.observe(lock!.close());
    },
  );
  test(
    'engine detach retains an unfinished publication and refuses old graph admission',
    () async {
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => first,
      )..bindPublicationDatabase(db);
      final locator = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          Uint8List.fromList([1]),
        ),
      );
      final lock = File(
        '${storage.root.path}.publication-locks/${stripe(first)}.lock',
      );
      expect(OwnedFileLock.detachEngine(), isEmpty);
      expect(await custody.probe(lock), 73);
      await expectLater(
        custody.publication(
          storage,
          storage.writeOwnedUnique(
            'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
            Uint8List.fromList([2]),
          ),
        ),
        throwsA(isA<WorkspacePublicationBusy>()),
      );
      await custody.reject(storage, locator);
      expect(await custody.probe(lock), 0);
      OwnedFileLock.reattachEngine();
      final successor = WorkspaceStoragePaths(
        storage.root,
        publicationStageUuid: () => first,
      )..bindPublicationDatabase(db);
      final next = await custody.publication(
        successor,
        successor.writeOwnedUnique(
          'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
          Uint8List.fromList([3]),
        ),
      );
      await custody.reject(successor, next);
      expect(await lock.exists(), isTrue);
    },
  );

  test(
    'detach stops an idle workspace graph after its last lock was released',
    () async {
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => first,
      )..bindPublicationDatabase(db);
      final locator = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          Uint8List.fromList([1]),
        ),
      );
      await custody.reject(storage, locator);
      expect(OwnedFileLock.detachEngine(), isEmpty);
      await expectLater(
        custody.publication(
          storage,
          storage.writeOwnedUnique(
            'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
            Uint8List.fromList([2]),
          ),
        ),
        throwsA(isA<WorkspacePublicationBusy>()),
      );
    },
  );

  test(
    'idle workspace native lock closes before detach can kill its isolate',
    () async {
      if (Platform.isWindows) return;
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      var observedSyncClose = false;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => first,
        publicationCloser: (lock) async {
          custody.nativeLocks.add(lock);
          final closing = lock.close();
          observedSyncClose = lock.isClosed;
          expect(OwnedFileLock.detachEngine(), isEmpty);
          await closing;
        },
      )..bindPublicationDatabase(db);
      final locator = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          Uint8List.fromList([1]),
        ),
      );
      await custody.reject(storage, locator);
      expect(observedSyncClose, isTrue);
      final lock = File(
        '${storage.root.path}.publication-locks/${stripe(first)}.lock',
      );
      expect(await custody.probe(lock), 0);
      expect(await lock.exists(), isTrue);
    },
  );

  test('nested SQL rollback releases every stripe lease', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final custody = _StripeCustody();
    addTearDown(custody.close);
    final root = await custody.createRoot();
    final prior = PathProviderPlatform.instance;
    PathProviderPlatform.instance = Paths(root);
    AppDirectories.clearCache();
    custody.restore = () {
      PathProviderPlatform.instance = prior;
      AppDirectories.clearCache();
    };
    final failure = RevisionFailure();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(failure),
    );
    custody.database = db;
    var next = 0;
    final storage = WorkspaceStoragePaths(
      Directory(p.join(root.path, 'workspace')),
      publicationStageUuid: () => [first, second][next++ % 2],
    );
    final repo = ProjectRepository(db, workspaceStorage: () async => storage);
    final project = await repo.createProject(name: 'Rollback');
    failure.armed = true;
    await expectLater(
      custody.observe(
        repo.writeBinaryFile(
          projectId: project.id,
          fileName: 'screen.jpg',
          bytes: [0xff, 0xd8, 0xff, 0xd9],
          mimeType: 'image/jpeg',
        ),
      ),
      throwsA(same(failure.error)),
    );
    expect(await db.select(db.projectFiles).get(), isEmpty);
    expect(await db.select(db.workspaceFiles).get(), isEmpty);
    expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    final owner = await custody.lock(
      OwnedFileLock.tryAcquire(
        File('${storage.root.path}.publication-locks/${stripe(first)}.lock'),
      ),
    );
    expect(owner, isNotNull);
    await custody.observe(owner!.close());
  });
  test(
    'body failure releases and joins the original held native close',
    () async {
      final custody = _StripeCustody();
      addTearDown(custody.close);
      final root = await custody.createRoot();
      final db = createTestDatabase();
      custody.database = db;
      final entered = Completer<void>();
      final release = Completer<void>();
      custody.releaseHeld.add(() {
        if (!release.isCompleted) release.complete();
      });
      OwnedFileLock? originalLock;
      var nativeClosed = false;
      final storage = WorkspaceStoragePaths(
        Directory(p.join(root.path, 'workspace')),
        publicationStageUuid: () => first,
        publicationCloser: (lock) async {
          originalLock = lock;
          custody.nativeLocks.add(lock);
          entered.complete();
          await release.future;
          await lock.close();
          nativeClosed = true;
        },
      )..bindPublicationDatabase(db);
      final locator = await custody.publication(
        storage,
        storage.writeOwnedUnique(
          'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          Uint8List.fromList([1]),
        ),
      );
      final originalCleanup = custody.reject(storage, locator);
      final injected = StateError('synthetic_body_failure_while_close_held');
      Object? primary;
      StackTrace? primaryStack;
      try {
        await entered.future;
        expect(nativeClosed, isFalse);
        throw injected;
      } catch (error, stack) {
        primary = error;
        primaryStack = stack;
      } finally {
        try {
          await custody.close();
        } catch (error, stack) {
          throw _StripeCleanupFailure([
            if (primary != null) (primary, primaryStack!),
            if (error is _StripeCleanupFailure)
              ...error.failures
            else
              (error, stack),
          ]);
        }
      }
      await originalCleanup;
      expect(primary, same(injected));
      expect(nativeClosed, isTrue);
      expect(originalLock!.isClosed, isTrue);
      expect(await root.exists(), isFalse);
    },
  );
}

// The unchanged default test bound also bounds cleanup; expired or uncertain
// settlement retains the private root for the outer owner's retirement.
class _StripeCustody {
  final clock = Stopwatch()..start();
  Directory? root;
  AppDatabase? database;
  void Function()? restore;
  final releaseHeld = <void Function()>[];
  final publications = <WorkspaceStoragePaths, Set<String>>{};
  final nativeLocks = <OwnedFileLock>{};
  final settlements = <Future<void>>[];
  final operationErrors = <(Object, StackTrace)>[];
  bool syntheticCloseFailure = false;
  Future<void>? closing;

  Future<Directory> createRoot() => observe(
    Directory.systemTemp
        .createTemp('publication-stripe-')
        .then((created) => root = created),
  );

  Duration get remaining => const Duration(seconds: 30) - clock.elapsed;

  Future<T> join<T>(Future<T> operation) {
    if (remaining <= Duration.zero) {
      throw TimeoutException('Original stripe fixture window expired');
    }
    return operation.timeout(remaining);
  }

  Future<T> observe<T>(Future<T> operation) {
    // Observe settlement immediately while returning the ORIGINAL future:
    // its success/error still reaches the body assertion without translation.
    settlements.add(
      operation.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          operationErrors.add((error, stack));
        },
      ),
    );
    return operation;
  }

  Future<String> publication(
    WorkspaceStoragePaths storage,
    Future<String> operation,
  ) {
    return observe(
      operation.then((locator) {
        (publications[storage] ??= {}).add(locator);
        return locator;
      }),
    );
  }

  Future<void> reject(WorkspaceStoragePaths storage, String locator) => observe(
    storage.rejectPublication(locator).then((_) {
      publications[storage]?.remove(locator);
    }),
  );

  Future<OwnedFileLock?> lock(Future<OwnedFileLock?> operation) => observe(
    operation.then((lock) {
      if (lock != null) {
        nativeLocks.add(lock);
      }
      return lock;
    }),
  );

  // Out-of-process probe. The reply is observed, so `_close` joins it; the
  // per-reply bound lives in the server (the child is already warm).
  Future<int> probe(File file) {
    final server = _probeServer;
    if (server == null) throw StateError('Probe server is not running');
    return observe(server.probe(file));
  }

  Future<void> close() => closing ??= _close();

  Future<void> _close() async {
    final failures = <(Object, StackTrace)>[];
    var operationsSettled = true;
    Future<void> settle(Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stack) {
        failures.add((error, stack));
      }
    }

    try {
      for (final release in releaseHeld) {
        try {
          release();
        } catch (error, stack) {
          failures.add((error, stack));
        }
      }
      for (final operation in settlements.toList()) {
        try {
          await join(operation);
        } catch (error, stack) {
          operationsSettled = false;
          failures.add((error, stack));
        }
      }
      if (!operationsSettled) {
        throw _StripeCleanupFailure([...failures, ...operationErrors]);
      }
      for (final entry in publications.entries) {
        for (final locator in entry.value.toList()) {
          await settle(() => join(reject(entry.key, locator)));
        }
      }
      for (final lock in nativeLocks) {
        await settle(() => join(lock.close()));
      }
      if (operationErrors.any(
            (entry) => entry.$1 is WorkspacePublicationByteSettlementUnknown,
          ) ||
          (operationErrors.any(
                (entry) => entry.$1 is OwnedFileLockSettlementUnknown,
              ) &&
              !(syntheticCloseFailure &&
                  nativeLocks.isNotEmpty &&
                  nativeLocks.every((lock) => lock.isClosed)))) {
        failures.add((
          StateError('Native stripe settlement remains unknown'),
          StackTrace.current,
        ));
      }
      final db = database;
      if (db != null) {
        await settle(() async {
          final rows = await join(
            db.select(db.workspacePublicationStages).get(),
          );
          if (rows.isNotEmpty) {
            throw StateError('Stripe publication debt remains owned');
          }
        });
        if (failures.isEmpty) {
          await settle(() => join(db.close()));
        }
      }
    } finally {
      if (operationsSettled) {
        try {
          restore?.call();
        } catch (error, stack) {
          failures.add((error, stack));
        }
      }
    }
    if (failures.isEmpty && root != null) {
      await settle(() => join(root!.delete(recursive: true)));
    }
    if (failures.isNotEmpty) {
      throw _StripeCleanupFailure([...failures, ...operationErrors]);
    }
  }
}

class _StripeCleanupFailure implements Exception {
  _StripeCleanupFailure(this.failures);
  final List<(Object, StackTrace)> failures;
  @override
  String toString() =>
      'Stripe fixture cleanup failed; private root deletion unqualified: ${failures.map((entry) => entry.$1.runtimeType).join(', ')}';
}

// Test-only seam: --dart-define=STRIPE_PROBE_LAUNCH_DELAY_MS=16000 simulates a
// starved host. Zero (the default) leaves the probe launch untouched.
const _probeLaunchDelay = Duration(
  milliseconds: int.fromEnvironment('STRIPE_PROBE_LAUNCH_DELAY_MS'),
);

_ProbeServer? _probeServer;

/// One long-lived out-of-process `dart` child (`owned_file_lock_child.dart
/// serve`) shared by the whole file. It is still a separate OS process, so a
/// probe still proves cross-process native exclusion, but the JIT cold start
/// is paid once in `setUpAll` instead of once per probe inside a test window.
///
/// The child's stdin/stdout are one shared channel: probes run strictly one at
/// a time, each bounded by [replyBound]. A reply that does not arrive in time
/// leaves the channel in an unknown state, so the child is killed and every
/// later probe fails fast instead of reading a stale reply.
class _ProbeServer {
  _ProbeServer._(this._child, this._lines);

  static const replyBound = Duration(seconds: 15);
  static const readyBound = Duration(seconds: 90);

  final Process _child;
  final StreamIterator<String> _lines;
  final _stderr = StringBuffer();
  Future<void> _queue = Future<void>.value();
  Object? _failure;
  bool _closed = false;

  static Future<_ProbeServer> start() async {
    await Future<void>.delayed(_probeLaunchDelay);
    final child = await Process.start(
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/dart-sdk/bin/dart',
      [
        '--packages=.dart_tool/package_config.json',
        'test/fixtures/owned_file_lock_child.dart',
        'serve',
      ],
    );
    final lines = StreamIterator(
      child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final server = _ProbeServer._(child, lines);
    child.stderr.transform(utf8.decoder).forEach(server._stderr.write).ignore();
    try {
      final hasLine = await lines.moveNext().timeout(readyBound);
      if (!hasLine || lines.current != 'ready') {
        throw StateError(
          'Probe server did not start: ${hasLine ? lines.current : 'exited'} '
          '${server._stderr}',
        );
      }
    } catch (_) {
      await server.close();
      rethrow;
    }
    return server;
  }

  /// Returns the child's exit-code equivalent: 73 when the lock is held by
  /// another owner, 0 when it was free (and is released again).
  Future<int> probe(File file) {
    final reply = _queue.then((_) => _exchange(file));
    _queue = reply.then<void>((_) {}, onError: (Object _) {});
    return reply;
  }

  Future<int> _exchange(File file) async {
    final failure = _failure;
    if (failure != null || _closed) {
      throw StateError('Probe server unusable: ${failure ?? 'closed'}');
    }
    try {
      _child.stdin.writeln(file.path);
      await _child.stdin.flush();
      final hasLine = await _lines.moveNext().timeout(replyBound);
      if (!hasLine) {
        throw StateError('Probe server exited: $_stderr');
      }
      final reply = _lines.current;
      final status = int.tryParse(reply);
      if (status == null) {
        throw StateError('Probe server could not probe ${file.path}: $reply');
      }
      return status;
    } on TimeoutException catch (error) {
      _failure = error;
      _child.kill(ProcessSignal.sigkill);
      rethrow;
    } catch (error) {
      _failure ??= error;
      rethrow;
    }
  }

  /// Ends the child: EOF on stdin lets it finish, a kill bounds a stuck one.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _queue;
    try {
      await _child.stdin.close();
    } catch (_) {
      // The child may already be gone; the exit below settles it.
    }
    try {
      await _child.exitCode.timeout(const Duration(seconds: 10));
    } on TimeoutException {
      _child.kill(ProcessSignal.sigkill);
      await _child.exitCode;
    }
    await _lines.cancel();
  }
}

class RevisionFailure extends QueryInterceptor {
  bool armed = false;
  final error = StateError('synthetic_stripe_transaction_failure');
  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (armed &&
        statement.startsWith('INSERT INTO "workspace_file_revisions"')) {
      armed = false;
      throw error;
    }
    return executor.runInsert(statement, args);
  }
}

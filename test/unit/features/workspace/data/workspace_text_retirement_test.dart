// SPDX-License-Identifier: MIT
import 'dart:async';
import '../../../../helpers/silent_error_log_capture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';

import 'workspace_document_snapshot_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DocumentSnapshotFixture fixture;
  setUp(() async {
    fixture = DocumentSnapshotFixture();
    await fixture.open();
  });
  tearDown(() => fixture.close());

  Future<void> prepare() =>
      fixture.write('/home/source.pdf', utf8.encode('%PDF-source'));

  test(
    'held document extraction keeps original partition drain pending through actual join',
    () async {
      await prepare();
      final entered = Completer<void>();
      final release = Completer<void>();
      fixture.pdf.action = (request) async {
        entered.complete();
        await release.future;
        request.checkCurrent?.call();
        return const FixedPdfResult(
          FixedPdfCategory.complete,
          text: 'old owner',
        );
      };
      final read = fixture.files.readTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/source.pdf'),
      );
      final outcome = expectLater(
        read,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await entered.future;
      var drained = false;
      final drain = fixture.admission.closeAndWait().then<void>(
        (_) => drained = true,
      );
      await Future<void>.value();
      expect(drained, false);
      expect(release.isCompleted, false);
      expect(
        () => fixture.admission.open(fixture.db.localDataIdentity),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      release.complete();
      await outcome;
      await drain;
      expect(drained, true);
      expect(fixture.pdf.calls, 1);
    },
  );

  test(
    'exact denied caller revision waits for admitted parser then refuses publication',
    () async {
      await prepare();
      final entered = Completer<void>();
      final release = Completer<void>();
      var revision = 1;
      fixture.pdf.action = (request) async {
        entered.complete();
        await release.future;
        return const FixedPdfResult(
          FixedPdfCategory.complete,
          text: 'old result',
        );
      };
      var settled = false;
      final read = fixture.files.readTextSnapshot(
        DocumentSnapshotFixture.scope,
        WorkspacePath.parse('/home/source.pdf'),
        checkCurrent: () {
          if (revision != 1) throw const LocalDataWorkAdmissionException();
        },
      );
      final observed = expectLater(
        read,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      ).then<void>((_) => settled = true);
      await entered.future;
      revision = 2;
      await Future<void>.value();
      expect(settled, false);
      release.complete();
      await observed;
      expect(settled, true);
    },
  );

  test(
    'native cleanup debt preserves identical owner and original future until successful join',
    () async {
      await prepare();
      final native = Object();
      final retirement = Completer<void>();
      final debt = CodeNativeCleanupDebt(
        owner: native,
        actualRetirement: retirement.future,
      );
      fixture.pdf.action = (_) async => throw debt;
      await expectLater(
        fixture.files.readTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(same(debt)),
      );
      expect(identical(debt.owner, native), true);
      expect(identical(debt.actualRetirement, retirement.future), true);
      await expectLater(
        fixture.files.readTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect(fixture.pdf.calls, 1);
      var drained = false;
      final drain = fixture.admission.closeAndWait().then<void>(
        (_) => drained = true,
      );
      await Future<void>.value();
      expect(drained, false);
      retirement.complete();
      await debt.actualRetirement;
      await drain;
      expect(drained, true);
      fixture.admission.open(fixture.db.localDataIdentity);
      // The old storage facade still captures the retired original generation.
      await expectLater(
        fixture.files.readTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(fixture.pdf.calls, 1);
    },
  );

  test(
    'failed original native retirement retains debt without fake successful drain',
    () async {
      await prepare();
      final native = Object();
      final retirement = Completer<void>();
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final originalError = StateError('private-canary');
      final debt = CodeNativeCleanupDebt(
        owner: native,
        actualRetirement: retirement.future,
      );
      fixture.pdf.action = (_) async => throw debt;
      await expectLater(
        fixture.files.readTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(same(debt)),
      );
      final failure = expectLater(
        debt.actualRetirement,
        throwsA(same(originalError)),
      );
      retirement.completeError(originalError);
      await failure;
      await Future<void>.value();
      logs.expectFailure(
        event: 'ui.async_dependency.degraded',
        source: 'workspace_storage_paths',
        type: 'StateError',
      );
      await expectLater(
        fixture.files.readTextSnapshot(
          DocumentSnapshotFixture.scope,
          WorkspacePath.parse('/home/source.pdf'),
        ),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      var drained = false;
      unawaited(
        fixture.admission.closeAndWait().then<void>((_) => drained = true),
      );
      await Future<void>.value();
      expect(drained, false);
      expect(
        () => fixture.admission.open(fixture.db.localDataIdentity),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect(fixture.pdf.calls, 1);
    },
  );

  test(
    'never-settled debt remains tied to original admission until explicit same future settlement',
    () async {
      final native = Object();
      final retirement = Completer<void>();
      await fixture.storage.runAdmitted(() async {
        fixture.storage.retainReadCleanupDebt(
          owner: native,
          actualRetirement: retirement.future,
        );
      });
      expect(
        () => fixture.storage.checkReadCurrent(),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      var drained = false;
      final drain = fixture.admission.closeAndWait().then<void>(
        (_) => drained = true,
      );
      for (var i = 0; i < 4; i++) {
        await Future<void>.value();
      }
      expect(drained, false);
      retirement.complete();
      await drain;
      expect(drained, true);
    },
  );

  test(
    'debt cannot retain or grant admission outside the actual active invocation',
    () async {
      final retirement = Completer<void>();
      expect(
        () => fixture.storage.retainReadCleanupDebt(
          owner: Object(),
          actualRetirement: retirement.future,
        ),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await fixture.admission.closeAndWait();
      retirement.complete();
    },
  );

  test(
    'same identity and barrier on a foreign storage instance do not authorize debt transfer',
    () async {
      final foreign = WorkspaceStoragePaths(
        Directory('${fixture.root.path}/foreign'),
        identity: fixture.db.localDataIdentity,
        admission: fixture.admission,
      );
      final retirement = Completer<void>();
      await fixture.storage.runAdmitted(() async {
        expect(
          () => foreign.retainReadCleanupDebt(
            owner: Object(),
            actualRetirement: retirement.future,
          ),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
      });
      await fixture.admission.closeAndWait();
      retirement.complete();
    },
  );

  test(
    'escaped completed invocation cannot retain an unrelated cleanup owner',
    () async {
      final escaped = Completer<void>();
      late Future<void> effect;
      final retirement = Completer<void>();
      await fixture.storage.runAdmitted(() async {
        effect = escaped.future.then<void>(
          (_) => fixture.storage.retainReadCleanupDebt(
            owner: Object(),
            actualRetirement: retirement.future,
          ),
        );
      });
      final outcome = expectLater(
        effect,
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      escaped.complete();
      await outcome;
      await fixture.admission.closeAndWait();
      retirement.complete();
    },
  );

  test(
    'cleanup debt may join after close begins without new-generation admission',
    () async {
      final closing = Completer<void>();
      final retirement = Completer<void>();
      final entered = Completer<void>();
      final effect = fixture.storage.runAdmitted(() async {
        entered.complete();
        await closing.future;
        fixture.storage.retainReadCleanupDebt(
          owner: Object(),
          actualRetirement: retirement.future,
        );
      });
      await entered.future;
      var drained = false;
      final drain = fixture.admission.closeAndWait().then<void>(
        (_) => drained = true,
      );
      closing.complete();
      await effect;
      await Future<void>.value();
      expect(drained, false);
      retirement.complete();
      await drain;
      expect(drained, true);
    },
  );

  test('already-complete original retirement releases exactly once', () async {
    final retirement = Completer<void>()..complete();
    await fixture.storage.runAdmitted(() async {
      fixture.storage.retainReadCleanupDebt(
        owner: Object(),
        actualRetirement: retirement.future,
      );
    });
    await fixture.admission.closeAndWait();
    fixture.admission.open(fixture.db.localDataIdentity);
  });
}

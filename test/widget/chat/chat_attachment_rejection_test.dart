// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/presentation/helpers/chat_attachment_handlers.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

const _owner = ValueKey('synthetic-drop-owner');

void main() {
  late Directory root;
  late String xlsx;
  late String notes;
  late ChatAttachmentHandlers handlers;
  late ProviderContainer container;
  late List<List<PickedAttachment>> delivered;
  // Admission checks still allowed; null means always admitted.
  int? checksLeft;

  setUp(() async {
    final parent = await Directory(
      'build/attachment-rejection',
    ).create(recursive: true);
    root = await parent.createTemp('drop-');
    xlsx = '${root.path}/report.xlsx';
    notes = '${root.path}/notes.txt';
    File(xlsx).writeAsBytesSync([1, 2, 3]);
    File(notes).writeAsStringSync('notes');
    checksLeft = null;
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> pumpHandlers(WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: Consumer(
          builder: (context, ref, _) {
            handlers = ChatAttachmentHandlers(
              ref: ref,
              readFilePicker: FilePickerService.new,
              attachmentOwner: _owner,
              captureAdmission: () => () {
                final left = checksLeft;
                if (left == null) return true;
                checksLeft = left - 1;
                return left > 0;
              },
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    container = ProviderScope.containerOf(
      tester.element(find.byType(Consumer)),
    );
    delivered = [];
    container.listen(
      pendingPasteAttachmentsProvider(_owner),
      (_, next) => delivered.add(next),
    );
  }

  Future<void> drop(WidgetTester tester, List<String> paths) =>
      tester.runAsync(() => handlers.processDroppedFiles(paths));

  PendingPasteAttachmentsNotifier inbox() =>
      container.read(pendingPasteAttachmentsProvider(_owner).notifier);

  testWidgets('a drop delivers the refused file with the accepted one', (
    tester,
  ) async {
    await pumpHandlers(tester);
    await drop(tester, [xlsx, notes]);
    expect(delivered, hasLength(1));
    expect(
      container
          .read(pendingPasteAttachmentsProvider(_owner))
          .map((a) => a.name),
      ['notes.txt'],
    );
    final rejections = inbox().takeRejections();
    expect(rejections.map((r) => (r.name, r.reason)), [
      ('report.xlsx', AttachmentRejectionReason.unsupportedType),
    ]);
    expect(inbox().takeRejections(), isEmpty, reason: 'read once');
  });

  testWidgets('a drop of only refused files still reaches the composer', (
    tester,
  ) async {
    await pumpHandlers(tester);
    await drop(tester, [xlsx]);
    expect(delivered, [isEmpty]);
    expect(inbox().takeRejections().map((r) => r.name), ['report.xlsx']);
  });

  testWidgets('a drop that loses its admission delivers nothing', (
    tester,
  ) async {
    await pumpHandlers(tester);
    // Admitted at the start and before the file is read, not after it.
    checksLeft = 3;
    await drop(tester, [xlsx]);
    expect(delivered, isEmpty);
    expect(inbox().takeRejections(), isEmpty);
  });

  testWidgets('an owner change drops refusals not yet shown', (tester) async {
    await pumpHandlers(tester);
    await drop(tester, [xlsx]);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('synthetic-user'));
    expect(container.read(pendingPasteAttachmentsProvider(_owner)), isEmpty);
    expect(inbox().takeRejections(), isEmpty);
  });
}

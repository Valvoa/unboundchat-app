// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/update_dialog.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  final info = UpdateInfo.fromLegacyAndroidJson({
    'version': '1.5.141',
    'build_number': 526,
    'download_url': 'https://releases.unboundchat.net/example',
    'release_notes': 'Faster search\nSmoother chat scrolling\nSmall fixes',
  });
  final available = UpdateCheckResult.available(
    updateInfo: info,
    currentVersion: '1.5.140',
    currentBuildNumber: 525,
  );
  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final state in ['checking', 'available', 'downloading']) {
        testWidgets(
          'update $state ${brightness.name} ${formFactor.name} golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            final snapshot = UpdateState(
              lastResult: available,
              isDownloading: state == 'downloading',
              downloadProgress: state == 'downloading' ? .48 : 0,
            );
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: [
                updateNotifierProvider.overrideWith(
                  () => _PreviewUpdateNotifier(snapshot),
                ),
              ],
              home: _UpdateLaunch(checking: state == 'checking'),
            );
            await tester.tap(find.text('Open'));
            await tester.pump();
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/update_dialog_${state}_${brightness.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}

class _PreviewUpdateNotifier extends UpdateNotifier {
  _PreviewUpdateNotifier(this.snapshot);
  final UpdateState snapshot;

  @override
  UpdateState build() => snapshot;
}

class _UpdateLaunch extends ConsumerWidget {
  const _UpdateLaunch({required this.checking});
  final bool checking;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: Center(
      child: TextButton(
        onPressed: () => checking
            ? showUpdateCheckingDialog(context)
            : showUpdateDialog(context, ref),
        child: const Text('Open'),
      ),
    ),
  );
}

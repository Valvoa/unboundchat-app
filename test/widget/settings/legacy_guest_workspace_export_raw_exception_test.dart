// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/test_app.dart';

const _marker = 'PRIVATE_LEGACY_EXPORT_MARKER';

void main() {
  late List<String> logLines;

  setUp(() async {
    await initTestPreferences();
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
  });

  testWidgets('recovery log export hides the exception marker', (tester) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: true,
      choice: null,
      automaticImportEligible: true,
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
          legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(
            ({bool manualRetry = false}) =>
                throw StateError('automatic import failed'),
          ),
          legacyGuestWorkspaceLogExporterProvider.overrideWithValue(
            () => throw StateError(_marker),
          ),
        ],
        child: const Scaffold(
          body: LegacyGuestWorkspaceOffer(child: Text('Account workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(LegacyGuestWorkspaceOffer)),
    )!;

    await tester.tap(
      find.byKey(const ValueKey('legacy-guest-import-export-logs')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text(l10n.failedToExportLogs(l10n.unknownError)),
      findsOneWidget,
    );
    expect(find.textContaining(_marker), findsNothing);
    expect(
      logLines.any(
        (line) => line.contains(
          'event=${LogEvents.settingsLegacyGuestDiagnosticLogsExportFailed.id}',
        ),
      ),
      isTrue,
    );
  });
}

final class _TestIdentityNotifier extends LocalDataIdentityNotifier {
  _TestIdentityNotifier(this.identity);

  final LocalDataIdentity identity;

  @override
  LocalDataIdentity build() => identity;
}

final class _TestSyncConfirmationNotifier
    extends LocalDataSyncConfirmationNotifier {
  _TestSyncConfirmationNotifier(this.identity);

  final LocalDataIdentity identity;

  @override
  LocalDataSyncConfirmationState build() =>
      LocalDataSyncConfirmationState(identity: identity, isRequired: false);
}

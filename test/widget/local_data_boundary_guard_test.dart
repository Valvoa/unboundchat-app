// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _ThrowingRetryController extends LocalDataPartitionController {
  int retryCalls = 0;

  @override
  LocalDataPartitionState build() {
    return LocalDataPartitionState.error(
      activeIdentity: const LocalDataIdentity.guest(),
      targetIdentity: LocalDataIdentity.authenticated('test-account'),
      errorCode: 'startup_failed',
    );
  }

  @override
  Future<bool> retryFailedOperation() async {
    retryCalls++;
    throw StateError('test retry failure');
  }
}

void main() {
  setUp(
    () => PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.198',
      buildNumber: '583',
      buildSignature: '',
    ),
  );
  late List<String> emittedLines;

  setUp(() {
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  testWidgets('error boundary contains and reports a thrown retry failure', (
    tester,
  ) async {
    late _ThrowingRetryController controller;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localDataPartitionControllerProvider.overrideWith(
            () => controller = _ThrowingRetryController(),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: LocalDataBoundary(isError: true)),
        ),
      ),
    );

    await tester.tap(find.text('Try again'));
    await tester.pump();

    expect(controller.retryCalls, 1);
    expect(tester.takeException(), isNull);
    expect(
      emittedLines,
      contains(
        allOf(
          contains('event=storage.local_data_partition_retry.failed'),
          contains('timedOut=false'),
          contains('errorType=StateError'),
        ),
      ),
    );
    expect(find.byType(MaterialBanner), findsOneWidget);
  });
}

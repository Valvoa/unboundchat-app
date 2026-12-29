// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

const _captureEnabled = bool.fromEnvironment('HERMES_CAPTURE');
const _captureArabicFontDirectory = String.fromEnvironment(
  'HERMES_ARABIC_FONT_DIR',
);
const _captureRootKey = ValueKey('hermes-capture-root');
const _captureFontRequirement =
    'HERMES_CAPTURE=true requires HERMES_ARABIC_FONT_DIR to point to a '
    'directory containing both NotoSansArabic-Regular.ttf and '
    'NotoSansArabic-Bold.ttf.';

Future<ByteData> _loadFont(File file) async {
  final bytes = await file.readAsBytes();
  return ByteData.sublistView(bytes);
}

Future<void> _loadArabicCaptureFonts() async {
  if (_captureArabicFontDirectory.isEmpty) {
    throw StateError(_captureFontRequirement);
  }

  final directory = Directory(_captureArabicFontDirectory);
  final regular = File.fromUri(
    directory.uri.resolve('NotoSansArabic-Regular.ttf'),
  );
  final bold = File.fromUri(directory.uri.resolve('NotoSansArabic-Bold.ttf'));
  if (!await regular.exists() || !await bold.exists()) {
    throw StateError(_captureFontRequirement);
  }

  final arabicLoader = FontLoader('NotoSansArabic')
    ..addFont(_loadFont(regular))
    ..addFont(_loadFont(bold));
  await arabicLoader.load();
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUpAll(() async {
    if (_captureEnabled) {
      await _loadArabicCaptureFonts();
    }
    await loadDesignGoldenFonts();
  });

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets('remove agent row is a labelled semantic button', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      createTestApp(
        child: const HermesManagementScreen(),
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(
            _AccessibleRemote(
              topology: HermesRemoteManagementTopology(const []),
            ),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            const _AccessibleCache(),
          ),
          hermesE2eGatewaysProvider.overrideWith(
            (ref) async => {
              'agent': {'routing': 'hosted'},
            },
          ),
          cachedAgentProfilesProvider.overrideWithValue(const {
            'agent': AgentProfile(
              engine: AgentEngineKind.openclaw,
              state: AgentProfileState.ready,
              capabilities: AgentCapabilities.openclaw,
            ),
          }),
          e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
          // This semantics fixture has no encrypted transport. Status starts
          // independently of action admission, so let its probe settle.
          agentReachabilityProbeProvider.overrideWithValue((_) async {}),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('hermes-remove-agent-agent'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    final node = tester.getSemantics(row);
    expect(node.label, contains('Remove this agent'));
    expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
    expect(node.getSemanticsData().hasAction(ui.SemanticsAction.tap), isTrue);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'Arabic revoke text scrolls and both actions stay above the keyboard',
    (tester) async {
      _preparePhone(tester);
      final remote = _AccessibleRemote(topology: _oneGatewayTopology());
      await tester.pumpWidget(_stressApp(remote));
      await tester.pump();
      await _refresh(tester);
      final gatewayMenu = find.byKey(
        const ValueKey('hermes-gateway-actions-gateway-one'),
      );
      await _scrollMainTo(tester, gatewayMenu, 200);
      await tester.tap(gatewayMenu);
      await tester.pumpAndSettle();
      final l10n = _l10n(tester);
      await tester.tap(find.text(l10n.agentRemoveTitle));
      await tester.pumpAndSettle();

      final dialogScrollable = find.descendant(
        of: find.byKey(const ValueKey('hermes-dialog-scroll')),
        matching: find.byType(Scrollable),
      );
      final scrollState = tester.state<ScrollableState>(dialogScrollable);
      expect(scrollState.position.maxScrollExtent, greaterThan(0));
      await _capture(tester, 'arabic-revoke-top-320x640.png');
      await tester.drag(
        find.byKey(const ValueKey('hermes-dialog-scroll')),
        const Offset(0, -600),
      );
      await tester.pumpAndSettle();
      expect(
        scrollState.position.pixels,
        closeTo(scrollState.position.maxScrollExtent, 0.1),
      );
      final message = find.text(l10n.agentRemoveSimpleBody("Hermes"));
      expect(message, findsOneWidget);
      expect(
        tester.getSemantics(message).label,
        l10n.agentRemoveSimpleBody("Hermes"),
      );
      _expectInsideUsableViewport(
        tester,
        find.byKey(const ValueKey('hermes-dialog-cancel')),
      );
      _expectInsideUsableViewport(
        tester,
        find.byKey(const ValueKey('hermes-dialog-confirm')),
      );
      await _capture(tester, 'arabic-revoke-scrolled-320x640.png');
      await tester.tap(find.byKey(const ValueKey('hermes-dialog-confirm')));
      await tester.pumpAndSettle();

      expect(remote.revokedGateways, ['gateway-one']);
    },
  );

  testWidgets(
    'Arabic duplicate-enrollment dialog keeps all three actions usable',
    (tester) async {
      _preparePhone(tester);
      final remote = _AccessibleRemote(
        topology: _oneGatewayTopology(connected: false),
      );
      // This dialog has no text field, so a keyboard can never be inset while
      // it is up; the other Hermes dialogs keep the 240 px stress inset.
      await tester.pumpWidget(_stressApp(remote, viewInsets: EdgeInsets.zero));
      await tester.pump();
      await _refresh(tester);

      await _scrollMainTo(
        tester,
        find.byKey(const ValueKey('hermes-simple-choice')),
        200,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
      await tester.pump();
      final issue = find.byKey(const ValueKey('hermes-issue-enrollment-code'));
      await _scrollMainTo(tester, issue, 200);
      await tester.tap(issue);
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.text(l10n.hermesEnrollDuplicateTitle), findsOneWidget);
      final dialogScrollable = find.descendant(
        of: find.byKey(const ValueKey('hermes-dialog-scroll')),
        matching: find.byType(Scrollable),
      );
      final scrollState = tester.state<ScrollableState>(dialogScrollable);
      expect(scrollState.position.maxScrollExtent, greaterThan(0));
      await tester.drag(
        find.byKey(const ValueKey('hermes-dialog-scroll')),
        const Offset(0, -600),
      );
      await tester.pumpAndSettle();
      expect(
        scrollState.position.pixels,
        closeTo(scrollState.position.maxScrollExtent, 0.1),
      );

      for (final key in const [
        'hermes-enroll-duplicate-cancel',
        'hermes-enroll-duplicate-revoke',
        'hermes-enroll-duplicate-confirm',
      ]) {
        _expectInsideUsableViewport(tester, find.byKey(ValueKey(key)));
      }
      await _capture(tester, 'arabic-enroll-duplicate-320x640.png');

      await tester.tap(
        find.byKey(const ValueKey('hermes-enroll-duplicate-cancel')),
      );
      await tester.pumpAndSettle();
      expect(remote.revokedGateways, isEmpty);
    },
  );

  testWidgets('first and last large-list popup targets are fully reachable', (
    tester,
  ) async {
    final oldHitTestSetting = WidgetController.hitTestWarningShouldBeFatal;
    WidgetController.hitTestWarningShouldBeFatal = true;
    addTearDown(
      () => WidgetController.hitTestWarningShouldBeFatal = oldHitTestSetting,
    );
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final remote = _AccessibleRemote(topology: _stressTopology());
    await tester.pumpWidget(
      _stressApp(
        remote,
        locale: const Locale('en'),
        textScaler: TextScaler.noScaling,
        viewInsets: EdgeInsets.zero,
      ),
    );
    await tester.pump();
    await _refresh(tester);

    final first = find.byKey(
      const ValueKey('hermes-gateway-actions-gateway-shared-1'),
    );
    await _scrollMainTo(tester, first, 300);
    _expectInsideMainViewport(tester, first);
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(find.text('Remove this agent'), findsOneWidget);
    expect(find.text('Archive channel'), findsNothing);
    await _capture(tester, 'large-list-first-channel-menu-412x892.png');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    final last = find.byKey(
      const ValueKey('hermes-gateway-actions-gateway-shared-5'),
    );
    await _scrollMainTo(tester, last, 500);
    _expectInsideMainViewport(tester, last);
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(find.text('Remove this agent'), findsOneWidget);
    expect(find.text('Restore'), findsNothing);
    await _capture(tester, 'large-list-last-channel-menu-412x892.png');
    expect(tester.takeException(), isNull);
  });
}

Widget _stressApp(
  _AccessibleRemote remote, {
  Locale locale = const Locale('ar'),
  TextScaler textScaler = const TextScaler.linear(2),
  EdgeInsets viewInsets = const EdgeInsets.only(bottom: 240),
}) {
  return ProviderScope(
    overrides: [
      platformConnectivityStreamProvider.overrideWith(
        (_) => Stream.value(NetworkStatus.online),
      ),
      connectivityCheckProvider.overrideWithValue(
        () async => NetworkStatus.online,
      ),
      hermesManagementAccessProvider.overrideWithValue(
        HermesManagementAccess.ready,
      ),
      hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
      hermesManagementCacheRepositoryProvider.overrideWithValue(
        const _AccessibleCache(),
      ),
      hermesManagementRelayBaseUriProvider.overrideWithValue(
        Uri.parse('https://relay.example.test/api'),
      ),
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: locale,
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: _accessibilityTheme(),
      builder: (context, child) => RepaintBoundary(
        key: _captureRootKey,
        child: MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: textScaler,
            viewInsets: viewInsets,
            disableAnimations: true,
          ),
          child: child!,
        ),
      ),
      home: const HermesManagementScreen(),
    ),
  );
}

ThemeData _accessibilityTheme() {
  final base = AppTheme.light;
  if (!_captureEnabled) return base;

  const fallback = ['NotoSansArabic'];
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamilyFallback: fallback),
    primaryTextTheme: base.primaryTextTheme.apply(fontFamilyFallback: fallback),
  );
}

void _preparePhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(320, 640);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

AppLocalizations _l10n(WidgetTester tester) =>
    AppLocalizations.of(tester.element(find.byType(HermesManagementScreen)))!;

Future<void> _refresh(WidgetTester tester) async {
  final container = ProviderScope.containerOf(
    tester.element(find.byType(HermesManagementScreen)),
  );
  await container.read(hermesManagementControllerProvider.notifier).refresh();
  await tester.pumpAndSettle();
}

Finder get _managementScrollable => find
    .descendant(
      of: find.byKey(const ValueKey('hermes-management-scroll')),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      ),
    )
    .first;

Future<void> _scrollMainTo(
  WidgetTester tester,
  Finder target,
  double step,
) async {
  await tester.scrollUntilVisible(
    target,
    step,
    scrollable: _managementScrollable,
  );
  await tester.pump();
  for (var attempt = 0; attempt < 10; attempt++) {
    final rect = tester.getRect(target);
    final usable = _mainViewport(tester);
    if (rect.left >= usable.left &&
        rect.top >= usable.top &&
        rect.right <= usable.right &&
        rect.bottom <= usable.bottom) {
      return;
    }
    final delta = rect.bottom > usable.bottom
        ? -(rect.bottom - usable.bottom + 16).clamp(16, step)
        : (usable.top - rect.top + 16).clamp(16, step);
    await tester.drag(_managementScrollable, Offset(0, delta.toDouble()));
    await tester.pump();
  }
}

void _expectInsideMainViewport(WidgetTester tester, Finder target) {
  final rect = tester.getRect(target);
  final viewport = _mainViewport(tester);
  expect(rect.width, greaterThanOrEqualTo(44));
  expect(rect.height, greaterThanOrEqualTo(44));
  expect(rect.left, greaterThanOrEqualTo(viewport.left));
  expect(rect.top, greaterThanOrEqualTo(viewport.top));
  expect(rect.right, lessThanOrEqualTo(viewport.right));
  expect(rect.bottom, lessThanOrEqualTo(viewport.bottom));
}

Rect _mainViewport(WidgetTester tester) =>
    tester.getRect(_managementScrollable).intersect(_usableViewport(tester));

void _expectInsideUsableViewport(WidgetTester tester, Finder target) {
  final usable = _usableViewport(tester);
  final rect = tester.getRect(target);
  expect(rect.width, greaterThanOrEqualTo(44));
  expect(rect.height, greaterThanOrEqualTo(44));
  expect(rect.left, greaterThanOrEqualTo(usable.left));
  expect(rect.top, greaterThanOrEqualTo(usable.top));
  expect(rect.right, lessThanOrEqualTo(usable.right));
  expect(rect.bottom, lessThanOrEqualTo(usable.bottom));
}

Rect _usableViewport(WidgetTester tester) {
  final media = MediaQuery.of(
    tester.element(find.byType(HermesManagementScreen)),
  );
  return Rect.fromLTWH(
    0,
    0,
    media.size.width,
    media.size.height - media.viewInsets.bottom,
  );
}

Future<void> _capture(WidgetTester tester, String name) async {
  if (!_captureEnabled) return;
  await tester.pump();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_captureRootKey),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final directory = Directory('build/hermes-setup-ui-review');
    await directory.create(recursive: true);
    await File(
      '${directory.path}/$name',
    ).writeAsBytes(bytes!.buffer.asUint8List());
  });
}

final class _AccessibleCache implements HermesManagementCacheRepository {
  const _AccessibleCache();

  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(HermesCachedManagementTopology(const []));
}

final class _AccessibleRemote implements HermesManagementRemoteRepository {
  _AccessibleRemote({required this.topology});

  final HermesRemoteManagementTopology topology;
  int createCalls = 0;
  final List<String> createdTargets = [];
  final List<String> renamedTargets = [];
  final List<String> revokedGateways = [];

  @override
  HermesManagementRemoteOperation beginOperation() =>
      _AccessibleOperation(this);
}

final class _AccessibleOperation implements HermesManagementRemoteOperation {
  const _AccessibleOperation(this.remote);

  final _AccessibleRemote remote;

  @override
  Future<HermesRemoteManagementTopology> refresh() async => remote.topology;

  @override
  Future<HermesRemoteManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) async {
    remote.createCalls++;
    remote.createdTargets.add('$gatewayId/$displayName');
    return HermesRemoteManagementChannel(
      gatewayId: gatewayId,
      channelId: 'created-channel',
      displayName: displayName,
      archived: false,
      home: false,
      createdAt: DateTime.utc(2026, 9, 7),
    );
  }

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) async {}

  @override
  Future<HermesRemoteEnrollmentCode> issueEnrollmentCode() =>
      throw UnimplementedError();

  @override
  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    remote.renamedTargets.add('$gatewayId/$channelId/$displayName');
    return HermesRemoteManagementChannel(
      gatewayId: gatewayId,
      channelId: channelId,
      displayName: displayName,
      archived: false,
      home: false,
      createdAt: DateTime.utc(2026, 9, 7),
    );
  }

  @override
  Future<void> revokeGateway(String gatewayId) async {
    remote.revokedGateways.add(gatewayId);
  }

  @override
  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) => throw UnimplementedError();

  @override
  Future<bool> synchronizeRuntime() async => true;

  @override
  void close() {}
}

HermesRemoteManagementTopology _oneGatewayTopology({bool connected = true}) =>
    HermesRemoteManagementTopology([
      HermesRemoteManagementGateway(
        gatewayId: 'gateway-one',
        connected: connected,
        createdAt: DateTime.utc(2026, 9, 7),
        channels: [
          HermesRemoteManagementChannel(
            gatewayId: 'gateway-one',
            channelId: 'channel-one',
            displayName: 'قناة من هرمس',
            archived: false,
            home: false,
            createdAt: DateTime.utc(2026, 9, 7),
          ),
        ],
      ),
    ]);

HermesRemoteManagementTopology _stressTopology() =>
    HermesRemoteManagementTopology([
      for (var gatewayIndex = 1; gatewayIndex <= 5; gatewayIndex++)
        HermesRemoteManagementGateway(
          gatewayId: 'gateway-shared-$gatewayIndex',
          connected: gatewayIndex.isOdd,
          createdAt: DateTime.utc(2026, 9, 7),
          channels: [
            for (var channelIndex = 1; channelIndex <= 32; channelIndex++)
              HermesRemoteManagementChannel(
                gatewayId: 'gateway-shared-$gatewayIndex',
                channelId: 'channel-$gatewayIndex-$channelIndex',
                displayName: channelIndex == 32
                    ? 'Agent $gatewayIndex channel $channelIndex '
                          '${List.filled(101, 'Z').join()}'
                    : 'Agent $gatewayIndex channel $channelIndex',
                archived: channelIndex.isEven,
                home: channelIndex == 1,
                createdAt: DateTime.utc(2026, 9, 7),
              ),
          ],
        ),
    ]);

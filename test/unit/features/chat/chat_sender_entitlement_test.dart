// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/chat/data/providers/web_search_settings_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/domain/web_search_settings.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_sender.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_models.dart';

class _MockChatScrollController extends Mock implements ChatScrollController {}

class _MockAppLifecycleService extends Mock implements AppLifecycleService {}

class _MockFilePickerService extends Mock implements FilePickerService {}

class _MockConversationRepository extends Mock
    implements ConversationRepository {}

class _MockMessageRepository extends Mock implements MessageRepository {}

class _BlockingBudgetNotifier extends BudgetNotifier {
  static final warning = BudgetLimitsWarning(
    periods: [
      const BudgetPeriodWarning(
        period: BudgetPeriod.daily,
        spent: 2,
        limit: 1,
        percent: 200,
        level: BudgetWarningLevel.exceeded,
      ),
    ],
    source: BudgetSource.openRouter,
  );

  @override
  BudgetSettings build() =>
      const BudgetSettings(dailyLimit: 1, blockOnExceed: true);

  @override
  Future<bool> shouldBlockSending() async => true;

  @override
  BudgetWarning? getBudgetWarning() => warning;
}

/// Counts budget admission checks through a counter the test owns.
class _CountingBlockingBudgetNotifier extends _BlockingBudgetNotifier {
  _CountingBlockingBudgetNotifier(this._onCheck);

  final void Function() _onCheck;

  @override
  Future<bool> shouldBlockSending() {
    _onCheck();
    return super.shouldBlockSending();
  }
}

class _SecondAdmissionBlockedBudgetNotifier extends _BlockingBudgetNotifier {
  @override
  Future<bool> shouldBlockSending() async => false;

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async => null;
}

class _PermissiveBudgetNotifier extends BudgetNotifier {
  @override
  BudgetSettings build() => BudgetSettings.defaults;

  @override
  Future<bool> shouldBlockSending() async => false;

  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    return GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'blocked-persistence-test-admission',
      release: () {},
    );
  }
}

class _LocalizingWebSearchSettingsNotifier extends WebSearchSettingsNotifier {
  @override
  WebSearchSettings build() =>
      const WebSearchSettings(localizeSearchQueries: true);
}

typedef _SnackBarRecord = ({String message, SnackBarKind kind});

enum _AccountSwitch { none, toB, awayAndBack }

final _accountA = LocalDataIdentity.authenticated('synthetic-account-a');
final _accountB = LocalDataIdentity.authenticated('synthetic-account-b');

/// One real account switch step: the identity, then the barrier bound to it,
/// then the consent service rebuilt for it.
AiTransferConsentService _activateAccount(
  ProviderContainer container,
  LocalDataIdentity identity,
) {
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  container.invalidate(localDataWorkAdmissionBarrierProvider);
  final service = container.read(aiTransferConsentServiceProvider);
  expect(service, isNotNull);
  expect(service!.identity, identity);
  return service;
}

void _switchAccount(
  ProviderContainer container,
  _AccountSwitch accountSwitch,
  AiTransferConsentService serviceA1,
) {
  switch (accountSwitch) {
    case _AccountSwitch.none:
      return;
    case _AccountSwitch.toB:
      _activateAccount(container, _accountB);
    case _AccountSwitch.awayAndBack:
      _activateAccount(container, _accountB);
      final serviceA2 = _activateAccount(container, _accountA);
      expect(identical(serviceA2, serviceA1), isFalse);
  }
}

/// Mounts a [ChatSender] with the Apple AI-sharing check enabled, signed in
/// as account A.
Future<
  ({
    ProviderContainer container,
    ChatSender sender,
    List<_SnackBarRecord> snackBars,
    AiTransferConsentService serviceA1,
  })
>
_pumpAccountSwitchSender(
  WidgetTester tester, {
  required int? conversationId,
  required ConversationRepository conversations,
  required MessageRepository messages,
  BudgetNotifier Function()? budget,
  UnifiedModel model = testModelGpt4o,
  List<AiTransferPurpose>? reviews,
}) async {
  final snackBars = <_SnackBarRecord>[];
  late ProviderContainer container;
  late ChatSender sender;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        selectedModelProvider.overrideWithValue(model),
        if (budget != null) budgetProvider.overrideWith(budget),
        conversationRepositoryProvider.overrideWithValue(conversations),
        messageRepositoryProvider.overrideWithValue(messages),
        effectiveProProvider.overrideWithValue(true),
        aiTransferConsentApplePlatformProvider.overrideWithValue(true),
      ],
      child: Consumer(
        builder: (context, ref, _) {
          container = ProviderScope.containerOf(context);
          sender = ChatSender(
            reviewTransfers: reviews == null
                ? null
                : (requests, current) async {
                    reviews.addAll(requests.map((request) => request.purpose));
                    return false;
                  },
            ref: ref,
            container: container,
            scroll: _MockChatScrollController(),
            lifecycle: _MockAppLifecycleService(),
            filePicker: _MockFilePickerService(),
            getConversationId: () => conversationId,
            setConversationId: (_) {},
            notifyConversationCreated: (_) {},
            attachStreamingObservers: () {},
            isMounted: () => true,
            showSnackBar:
                ({
                  required String message,
                  SnackBarKind kind = SnackBarKind.neutral,
                  String? actionLabel,
                  VoidCallback? onAction,
                }) {
                  snackBars.add((message: message, kind: kind));
                },
          );
          return const SizedBox();
        },
      ),
    ),
  );
  final serviceA1 = _activateAccount(container, _accountA);
  return (
    container: container,
    sender: sender,
    snackBars: snackBars,
    serviceA1: serviceA1,
  );
}

/// Starts Send as account A and applies [accountSwitch] while Send waits on
/// its only await before the AI-sharing check.
Future<
  ({
    bool sent,
    int budgetChecks,
    List<_SnackBarRecord> snackBars,
    _MockConversationRepository conversations,
    _MockMessageRepository messages,
  })
>
_sendAcrossSwitch(WidgetTester tester, _AccountSwitch accountSwitch) async {
  final conversations = _MockConversationRepository();
  final messages = _MockMessageRepository();
  var budgetChecks = 0;
  final harness = await _pumpAccountSwitchSender(
    tester,
    conversationId: null,
    conversations: conversations,
    messages: messages,
    budget: () => _CountingBlockingBudgetNotifier(() => budgetChecks++),
  );
  final l10n = lookupAppLocalizations(const Locale('en'));

  final pending = harness.sender.sendText(
    l10n,
    'synthetic-send-text',
    const [],
  );
  _switchAccount(harness.container, accountSwitch, harness.serviceA1);
  final sent = await pending;

  return (
    sent: sent,
    budgetChecks: budgetChecks,
    snackBars: harness.snackBars,
    conversations: conversations,
    messages: messages,
  );
}

/// Starts Retry as account A and applies [accountSwitch] while Retry waits on
/// `getMessages`, after its conversation check has passed.
Future<
  ({
    List<_SnackBarRecord> snackBars,
    _MockConversationRepository conversations,
    _MockMessageRepository messages,
  })
>
_retryAcrossSwitch(WidgetTester tester, _AccountSwitch accountSwitch) async {
  final conversations = _MockConversationRepository();
  final messages = _MockMessageRepository();
  var conversationReads = 0;
  when(() => conversations.getConversation(42)).thenAnswer(
    (_) async =>
        ++conversationReads == 1 ? buildTestConversation(id: 42) : null,
  );
  final messagesReached = Completer<void>();
  final messageRows = Completer<List<Message>>();
  when(() => messages.getMessages(42)).thenAnswer((_) {
    messagesReached.complete();
    return messageRows.future;
  });
  final harness = await _pumpAccountSwitchSender(
    tester,
    conversationId: 42,
    conversations: conversations,
    messages: messages,
  );
  final l10n = lookupAppLocalizations(const Locale('en'));

  final pending = harness.sender.retryLast(l10n);
  await messagesReached.future;
  _switchAccount(harness.container, accountSwitch, harness.serviceA1);
  messageRows.complete([
    buildTestMessage(id: 1, conversationId: 42),
    buildTestMessage(
      id: 2,
      conversationId: 42,
      role: MessageRole.assistant,
      status: MessageStatus.failed,
    ),
  ]);
  await pending;

  return (
    snackBars: harness.snackBars,
    conversations: conversations,
    messages: messages,
  );
}

void main() {
  test('send-time tool toggles stay enabled without Pro', () {
    final container = ProviderContainer(
      overrides: [effectiveProProvider.overrideWithValue(false)],
    );
    addTearDown(container.dispose);
    final toggles = entitlementMaskedSendToggles(
      webSearchUnlocked: container.read(
        featureUnlockedProvider(PremiumFeature.webSearch),
      ),
      zdrUnlocked: container.read(
        featureUnlockedProvider(PremiumFeature.zeroDataRetention),
      ),
      webSearchEnabled: true,
      zdrEnabled: true,
    );

    expect(toggles.webSearch, isTrue);
    expect(toggles.zdr, isTrue);
  });

  test('disabled tool choices stay disabled', () {
    final toggles = entitlementMaskedSendToggles(
      webSearchUnlocked: true,
      zdrUnlocked: true,
      webSearchEnabled: false,
      zdrEnabled: false,
    );

    expect(toggles.webSearch, isFalse);
    expect(toggles.zdr, isFalse);
  });

  testWidgets('sendText blocks when the budget is exceeded and warns', (
    tester,
  ) async {
    ({String message, SnackBarKind kind})? shownSnackBar;
    late ProviderContainer container;
    late ChatSender sender;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWithValue(testModelGpt4o),
          budgetProvider.overrideWith(_BlockingBudgetNotifier.new),
          effectiveProProvider.overrideWithValue(true),
          webSearchSettingsProvider.overrideWith(
            _LocalizingWebSearchSettingsNotifier.new,
          ),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context);
            sender = ChatSender(
              ref: ref,
              container: container,
              scroll: _MockChatScrollController(),
              lifecycle: _MockAppLifecycleService(),
              filePicker: _MockFilePickerService(),
              getConversationId: () => null,
              setConversationId: (_) {},
              notifyConversationCreated: (_) {},
              attachStreamingObservers: () {},
              isMounted: () => true,
              showSnackBar:
                  ({
                    required String message,
                    SnackBarKind kind = SnackBarKind.neutral,
                    String? actionLabel,
                    VoidCallback? onAction,
                  }) {
                    shownSnackBar = (message: message, kind: kind);
                  },
            );
            return const SizedBox();
          },
        ),
      ),
    );
    container.read(webSearchEnabledProvider.notifier).state = true;
    expect(
      container.read(webSearchSettingsProvider).localizeSearchQueries,
      isTrue,
    );

    final l10n = lookupAppLocalizations(const Locale('en'));
    await sender.sendText(l10n, 'paid search', const []);

    expect(shownSnackBar, (
      message:
          '${l10n.budgetDailyExceeded(r'$2.00', r'$1.00')}\n'
          '${l10n.budgetSourceOpenRouter}',
      kind: SnackBarKind.warning,
    ));
  });

  testWidgets('failed atomic admission leaves a resend suffix untouched', (
    tester,
  ) async {
    final conversations = _MockConversationRepository();
    final messages = _MockMessageRepository();
    late ProviderContainer container;
    late ChatSender sender;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWithValue(testModelGpt4o),
          budgetProvider.overrideWith(
            _SecondAdmissionBlockedBudgetNotifier.new,
          ),
          conversationRepositoryProvider.overrideWithValue(conversations),
          messageRepositoryProvider.overrideWithValue(messages),
          effectiveProProvider.overrideWithValue(true),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context);
            sender = ChatSender(
              ref: ref,
              container: container,
              scroll: _MockChatScrollController(),
              lifecycle: _MockAppLifecycleService(),
              filePicker: _MockFilePickerService(),
              getConversationId: () => null,
              setConversationId: (_) {},
              notifyConversationCreated: (_) {},
              attachStreamingObservers: () {},
              isMounted: () => true,
              showSnackBar:
                  ({
                    required String message,
                    SnackBarKind kind = SnackBarKind.neutral,
                    String? actionLabel,
                    VoidCallback? onAction,
                  }) {},
            );
            return const SizedBox();
          },
        ),
      ),
    );

    await sender.sendText(
      lookupAppLocalizations(const Locale('en')),
      'edited prompt',
      const [],
      resendUserMessageId: 7,
    );

    verifyNever(
      () => messages.prepareUserMessageForResend(
        conversationId: any(named: 'conversationId'),
        userMessageId: any(named: 'userMessageId'),
        content: any(named: 'content'),
        tokenCount: any(named: 'tokenCount'),
      ),
    );
    // The agent graph's run watcher is a Drift query stream; closing it
    // schedules a zero-delay cleanup timer, so unmount before the test ends.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('normal send persistence block shows localized feedback', (
    tester,
  ) async {
    await initTestPreferences();
    final conversations = _MockConversationRepository();
    final messages = _MockMessageRepository();
    when(() => conversations.getConversation(42)).thenAnswer((_) async => null);
    when(
      () => conversations.updateLastModel(42, any(), any()),
    ).thenAnswer((_) async {});
    when(
      () => messages.createMessage(
        conversationId: 42,
        content: 'typed text',
        role: MessageRole.user,
        status: MessageStatus.sent,
        tokenCount: 3,
      ),
    ).thenAnswer((_) async => null);

    late ProviderContainer container;
    late ChatSender sender;
    ({String message, SnackBarKind kind})? shownSnackBar;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          selectedModelProvider.overrideWithValue(testModelGpt4o),
          budgetProvider.overrideWith(_PermissiveBudgetNotifier.new),
          conversationRepositoryProvider.overrideWithValue(conversations),
          messageRepositoryProvider.overrideWithValue(messages),
          effectiveProProvider.overrideWithValue(true),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            container = ProviderScope.containerOf(context);
            sender = ChatSender(
              ref: ref,
              container: container,
              scroll: _MockChatScrollController(),
              lifecycle: _MockAppLifecycleService(),
              filePicker: _MockFilePickerService(),
              getConversationId: () => 42,
              setConversationId: (_) {},
              notifyConversationCreated: (_) {},
              attachStreamingObservers: () {},
              isMounted: () => true,
              showSnackBar:
                  ({
                    required String message,
                    SnackBarKind kind = SnackBarKind.neutral,
                    String? actionLabel,
                    VoidCallback? onAction,
                  }) {
                    shownSnackBar = (message: message, kind: kind);
                  },
            );
            return const SizedBox();
          },
        ),
      ),
    );
    final l10n = lookupAppLocalizations(const Locale('en'));

    await sender.sendText(l10n, 'typed text', const []);

    expect(shownSnackBar, (
      message: l10n.failedToSend,
      kind: SnackBarKind.error,
    ));
  });

  testWidgets('sendText reaches the budget when the account stays the same', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('en'));

    final result = await _sendAcrossSwitch(tester, _AccountSwitch.none);

    expect(result.sent, isFalse);
    expect(result.budgetChecks, 1);
    expect(result.snackBars, [
      (
        message:
            '${l10n.budgetDailyExceeded(r'$2.00', r'$1.00')}\n'
            '${l10n.budgetSourceOpenRouter}',
        kind: SnackBarKind.warning,
      ),
    ]);
  });

  testWidgets('sendText stops before the budget when the account changes', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('en'));

    final result = await _sendAcrossSwitch(tester, _AccountSwitch.toB);

    expect(result.sent, isFalse);
    expect(result.budgetChecks, 0);
    expect(result.snackBars, [
      (message: l10n.aiSharingReviewFailed, kind: SnackBarKind.error),
    ]);
    verifyZeroInteractions(result.messages);
    verifyZeroInteractions(result.conversations);
  });

  testWidgets(
    'sendText stops before the budget when the account changes away and back',
    (tester) async {
      final l10n = lookupAppLocalizations(const Locale('en'));

      final result = await _sendAcrossSwitch(
        tester,
        _AccountSwitch.awayAndBack,
      );

      expect(result.sent, isFalse);
      expect(result.budgetChecks, 0);
      expect(result.snackBars, [
        (message: l10n.aiSharingReviewFailed, kind: SnackBarKind.error),
      ]);
      verifyZeroInteractions(result.messages);
      verifyZeroInteractions(result.conversations);
    },
  );

  testWidgets(
    'retryLast reaches retryMessage when the account stays the same',
    (tester) async {
      final result = await _retryAcrossSwitch(tester, _AccountSwitch.none);

      verify(() => result.messages.getMessages(42)).called(1);
      verify(() => result.conversations.getConversation(42)).called(2);
      expect(result.snackBars, isEmpty);
    },
  );

  testWidgets('retryLast stops before retryMessage when the account changes', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('en'));

    final result = await _retryAcrossSwitch(tester, _AccountSwitch.toB);

    verify(() => result.messages.getMessages(42)).called(1);
    verify(() => result.conversations.getConversation(42)).called(1);
    expect(result.snackBars, [
      (message: l10n.aiSharingReviewFailed, kind: SnackBarKind.error),
    ]);
    verifyNoMoreInteractions(result.messages);
    verifyNoMoreInteractions(result.conversations);
  });

  testWidgets(
    'retryLast stops before retryMessage when the account changes away and back',
    (tester) async {
      final l10n = lookupAppLocalizations(const Locale('en'));

      final result = await _retryAcrossSwitch(
        tester,
        _AccountSwitch.awayAndBack,
      );

      verify(() => result.messages.getMessages(42)).called(1);
      verify(() => result.conversations.getConversation(42)).called(1);
      expect(result.snackBars, [
        (message: l10n.aiSharingReviewFailed, kind: SnackBarKind.error),
      ]);
      verifyNoMoreInteractions(result.messages);
      verifyNoMoreInteractions(result.conversations);
    },
  );
  for (final model in [testModelOpenAI, testModelGemini, testModelGpt4o]) {
    testWidgets(
      'Apple review keeps only existing title entries for ${model.provider}',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final reviews = <AiTransferPurpose>[];
        final harness = await _pumpAccountSwitchSender(
          tester,
          conversationId: null,
          conversations: _MockConversationRepository(),
          messages: _MockMessageRepository(),
          model: model,
          reviews: reviews,
          budget: _PermissiveBudgetNotifier.new,
        );
        await harness.sender.sendText(
          lookupAppLocalizations(const Locale('en')),
          'message',
          const [],
        );
        await tester.pumpWidget(const SizedBox());
        await tester.pump(Duration.zero);
        expect(
          reviews.first,
          anyOf(AiTransferPurpose.chat, AiTransferPurpose.agent),
        );
        expect(
          reviews.contains(AiTransferPurpose.title),
          model.provider == ApiProviderType.openRouter,
        );
      },
    );
  }
}

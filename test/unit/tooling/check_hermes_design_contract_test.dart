// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';

import '../../../tool/check_hermes_design_contract.dart';

const _bindingDiagnostic =
    'Rich Hermes status guard is missing loadConversationBinding(...).';
const _subscriptionDiagnostic =
    'Rich Hermes status guard is missing a store '
    'watch(...).listen(...) subscription with gatewayId and channelId.';
const _noticeDiagnostic =
    'Rich Hermes status guard is missing a visible '
    '_HermesTransientStatusNotice(...).';
const _scopeReadDiagnostic =
    'Rich Hermes status guard is missing '
    'ref.read(hermesChatScopeProvider).';
const _scopeListenDiagnostic =
    'Rich Hermes status guard is missing a ref.listen/ref.listenManual '
    'subscription to hermesChatScopeProvider.';
const _richRepositoryWatchDiagnostic =
    'Rich Hermes status guard is missing '
    'ref.watch(hermesRichMessengerRepositoryProvider).';
const _promptCardDiagnostic =
    'Hermes controls are missing an actual HermesPromptCard.';
const _promptActionDiagnostic =
    'Hermes controls are missing an answerPrompt(...) action.';
const _stopActionDiagnostic =
    'Hermes controls are missing a requestLiveStop(...) action.';
const _commandHelpDiagnostic =
    'Hermes controls are missing the composer-owned command help button.';
const _topologyWatchDiagnostic =
    'Hermes controls are missing a reactive cached topology watch.';
const _parentRouteDiagnostic =
    'Hermes controls are missing typed ChatRoute parent navigation.';

void main() {
  test('real binding subscription and visible notice syntax passes', () {
    final failures = checkHermesStatusDesignContract(const {
      'scope.dart': '''
void provide(ref) {
  ref.watch(hermesRichMessengerRepositoryProvider);
}
void bind(scope) {
  scope.richRepository.loadConversationBinding(conversationId);
  scope.transientStatusStore
      .watch(gatewayId: binding.gatewayId, channelId: binding.channelId)
      .listen(onStatus);
}
''',
      'surface.dart': '''
void init(ref) {
  ref.read(hermesChatScopeProvider);
  ref.listenManual(hermesChatScopeProvider, onScope);
}
Widget build() => _HermesTransientStatusNotice(status: status);
''',
    });

    expect(failures, isEmpty);
  });

  test('comment-only and string-only marker decoys fail', () {
    final failures = checkHermesStatusDesignContract(const {
      'decoys.dart': '''
// ref.read(hermesChatScopeProvider);
// ref.listenManual(hermesChatScopeProvider, onScope);
// ref.watch(hermesRichMessengerRepositoryProvider);
// repository.loadConversationBinding(conversationId);
// store.watch(gatewayId: gatewayId, channelId: channelId).listen(onStatus);
// _HermesTransientStatusNotice(status: status);
const markers = <String>[
  'ref.read(hermesChatScopeProvider)',
  'ref.listenManual(hermesChatScopeProvider, onScope)',
  'ref.watch(hermesRichMessengerRepositoryProvider)',
  'repository.loadConversationBinding(conversationId)',
  'store.watch(gatewayId: gatewayId, channelId: channelId).listen(onStatus)',
  '_HermesTransientStatusNotice(status: status)',
];
''',
    });

    expect(
      failures,
      containsAll(const <String>[
        _bindingDiagnostic,
        _subscriptionDiagnostic,
        _noticeDiagnostic,
        _scopeReadDiagnostic,
        _scopeListenDiagnostic,
        _richRepositoryWatchDiagnostic,
      ]),
    );
  });

  test('missing route scope binding has the intended diagnostics', () {
    final failures = checkHermesStatusDesignContract(const {
      'scope.dart': '''
void provide(ref) {
  ref.watch(hermesRichMessengerRepositoryProvider);
}
void bind(scope) {
  scope.richRepository.loadConversationBinding(conversationId);
  scope.transientStatusStore
      .watch(gatewayId: binding.gatewayId, channelId: binding.channelId)
      .listen(onStatus);
}
Widget build() => _HermesTransientStatusNotice(status: status);
''',
    });

    expect(failures, contains(_scopeReadDiagnostic));
    expect(failures, contains(_scopeListenDiagnostic));
    expect(failures, isNot(contains(_richRepositoryWatchDiagnostic)));
    expect(failures, isNot(contains(_bindingDiagnostic)));
    expect(failures, isNot(contains(_subscriptionDiagnostic)));
    expect(failures, isNot(contains(_noticeDiagnostic)));
  });

  test(
    'missing rich repository provider watch has the intended diagnostic',
    () {
      final failures = checkHermesStatusDesignContract(const {
        'scope.dart': '''
void bind(scope) {
  scope.richRepository.loadConversationBinding(conversationId);
  scope.transientStatusStore
      .watch(gatewayId: binding.gatewayId, channelId: binding.channelId)
      .listen(onStatus);
}
''',
        'surface.dart': '''
void init(ref) {
  ref.read(hermesChatScopeProvider);
  ref.listenManual(hermesChatScopeProvider, onScope);
}
Widget build() => _HermesTransientStatusNotice(status: status);
''',
      });

      expect(failures, contains(_richRepositoryWatchDiagnostic));
      expect(failures, isNot(contains(_scopeReadDiagnostic)));
      expect(failures, isNot(contains(_scopeListenDiagnostic)));
      expect(failures, isNot(contains(_bindingDiagnostic)));
      expect(failures, isNot(contains(_subscriptionDiagnostic)));
      expect(failures, isNot(contains(_noticeDiagnostic)));
    },
  );

  test('missing actual store subscription has the intended diagnostic', () {
    final failures = checkHermesStatusDesignContract(const {
      'missing_subscription.dart': '''
void provide(ref) {
  ref.watch(hermesRichMessengerRepositoryProvider);
}
void init(ref) {
  ref.read(hermesChatScopeProvider);
  ref.listenManual(hermesChatScopeProvider, onScope);
}
void bind(scope) {
  scope.richRepository.loadConversationBinding(conversationId);
}
Widget build() => _HermesTransientStatusNotice(status: status);
''',
    });

    expect(failures, contains(_subscriptionDiagnostic));
    expect(failures, isNot(contains(_bindingDiagnostic)));
    expect(failures, isNot(contains(_noticeDiagnostic)));
    expect(failures, isNot(contains(_scopeReadDiagnostic)));
    expect(failures, isNot(contains(_scopeListenDiagnostic)));
    expect(failures, isNot(contains(_richRepositoryWatchDiagnostic)));
  });

  test('missing visible notice has the intended diagnostic', () {
    final failures = checkHermesStatusDesignContract(const {
      'missing_notice.dart': '''
void provide(ref) {
  ref.watch(hermesRichMessengerRepositoryProvider);
}
void init(ref) {
  ref.read(hermesChatScopeProvider);
  ref.listenManual(hermesChatScopeProvider, onScope);
}
void bind(scope) {
  scope.richRepository.loadConversationBinding(conversationId);
  scope.transientStatusStore
      .watch(gatewayId: binding.gatewayId, channelId: binding.channelId)
      .listen(onStatus);
}
''',
    });

    expect(failures, contains(_noticeDiagnostic));
    expect(failures, isNot(contains(_bindingDiagnostic)));
    expect(failures, isNot(contains(_subscriptionDiagnostic)));
    expect(failures, isNot(contains(_scopeReadDiagnostic)));
    expect(failures, isNot(contains(_scopeListenDiagnostic)));
    expect(failures, isNot(contains(_richRepositoryWatchDiagnostic)));
  });

  test('actual controls syntax passes', () {
    final failures = checkHermesControlsDesignContract(const {
      'content.dart': '''
Widget buildPrompt() => HermesPromptCard(prompt: prompt);
''',
      'input.dart': '''
Widget buildHelp() => HermesCommandHelpButton(onInsert: insert);
''',
      'surface.dart': '''
void act(ref) {
  ref.watch(hermesCachedManagementTopologyProvider);
  route.answerPrompt(promptLocalMessageId: 1, optionId: 'once');
  route.requestLiveStop();
  final target = ChatRoute(2);
}
''',
    });
    expect(failures, isEmpty);
  });

  test('a narrowed select watch of the topology still counts as reactive', () {
    final failures = checkHermesControlsDesignContract(const {
      'surface.dart': '''
void act(ref) {
  ref.watch(hermesCachedManagementTopologyProvider.select((s) => s));
}
''',
    });
    expect(
      failures,
      isNot(
        contains(
          'Hermes controls are missing a reactive cached topology watch.',
        ),
      ),
    );
  });

  test('a read or a select on another provider is not a topology watch', () {
    final failures = checkHermesControlsDesignContract(const {
      'surface.dart': '''
void act(ref) {
  ref.read(hermesCachedManagementTopologyProvider);
  ref.watch(otherProvider.select((s) => s));
}
''',
    });
    expect(
      failures,
      contains('Hermes controls are missing a reactive cached topology watch.'),
    );
  });

  test('controls comments and string decoys fail every syntax anchor', () {
    final failures = checkHermesControlsDesignContract(const {
      'decoy.dart': '''
// HermesPromptCard(prompt: prompt)
// route.answerPrompt(promptLocalMessageId: 1, optionId: 'once')
// route.requestLiveStop()
// HermesCommandHelpButton(onInsert: insert)
// ref.watch(hermesCachedManagementTopologyProvider)
// ChatRoute(2)
const text = 'HermesPromptCard answerPrompt requestLiveStop ChatRoute';
''',
    });
    expect(
      failures,
      containsAll(const [
        _promptCardDiagnostic,
        _promptActionDiagnostic,
        _stopActionDiagnostic,
        _commandHelpDiagnostic,
        _topologyWatchDiagnostic,
        _parentRouteDiagnostic,
      ]),
    );
  });
}

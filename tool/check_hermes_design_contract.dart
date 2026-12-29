// SPDX-License-Identifier: MIT
import 'package:analyzer/dart/analysis/features.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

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

/// Checks the narrow source shape used by the rich Hermes status route.
///
/// Runtime widget tests remain the authority for ownership and cleanup. This
/// syntax check only prevents a comment or string from posing as runtime code.
List<String> checkHermesStatusDesignContract(Map<String, String> sources) {
  final visitor = _HermesStatusContractVisitor();
  for (final entry in sources.entries) {
    final parsed = parseString(
      content: entry.value,
      path: entry.key,
      featureSet: FeatureSet.latestLanguageVersion(),
      throwIfDiagnostics: false,
    );
    parsed.unit.accept(visitor);
  }
  return <String>[
    if (!visitor.hasBindingLookup) _bindingDiagnostic,
    if (!visitor.hasStoreSubscription) _subscriptionDiagnostic,
    if (!visitor.hasVisibleNotice) _noticeDiagnostic,
    if (!visitor.hasScopeRead) _scopeReadDiagnostic,
    if (!visitor.hasScopeListen) _scopeListenDiagnostic,
    if (!visitor.hasRichRepositoryWatch) _richRepositoryWatchDiagnostic,
  ];
}

/// Checks the syntax anchors for implemented controls without accepting text
/// comments or design-preview markup as runtime behavior.
List<String> checkHermesControlsDesignContract(Map<String, String> sources) {
  final visitor = _HermesControlsContractVisitor();
  for (final entry in sources.entries) {
    final parsed = parseString(
      content: entry.value,
      path: entry.key,
      featureSet: FeatureSet.latestLanguageVersion(),
      throwIfDiagnostics: false,
    );
    parsed.unit.accept(visitor);
  }
  return <String>[
    if (!visitor.hasPromptCard) _promptCardDiagnostic,
    if (!visitor.hasPromptAction) _promptActionDiagnostic,
    if (!visitor.hasStopAction) _stopActionDiagnostic,
    if (!visitor.hasCommandHelp) _commandHelpDiagnostic,
    if (!visitor.hasTopologyWatch) _topologyWatchDiagnostic,
    if (!visitor.hasParentRoute) _parentRouteDiagnostic,
  ];
}

final class _HermesControlsContractVisitor extends RecursiveAstVisitor<void> {
  bool hasPromptCard = false;
  bool hasPromptAction = false;
  bool hasStopAction = false;
  bool hasCommandHelp = false;
  bool hasTopologyWatch = false;
  bool hasParentRoute = false;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.methodName.name == 'answerPrompt') hasPromptAction = true;
    if (node.methodName.name == 'requestLiveStop') hasStopAction = true;
    if (node.methodName.name == 'HermesPromptCard') hasPromptCard = true;
    if (node.methodName.name == 'HermesCommandHelpButton') {
      hasCommandHelp = true;
    }
    if (node.methodName.name == 'ChatRoute') hasParentRoute = true;
    if (_isRefWatch(node, 'hermesCachedManagementTopologyProvider')) {
      hasTopologyWatch = true;
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final type = node.constructorName.type.toSource();
    if (type == 'HermesPromptCard') hasPromptCard = true;
    if (type == 'HermesCommandHelpButton') hasCommandHelp = true;
    if (type == 'ChatRoute') hasParentRoute = true;
    super.visitInstanceCreationExpression(node);
  }

  /// `ref.watch(provider)` or a narrowed `ref.watch(provider.select(...))`;
  /// both stay reactive to the provider.
  bool _isRefWatch(MethodInvocation node, String providerName) {
    final target = node.target;
    return target is SimpleIdentifier &&
        target.name == 'ref' &&
        node.methodName.name == 'watch' &&
        node.argumentList.arguments.any(
          (argument) =>
              (argument is SimpleIdentifier && argument.name == providerName) ||
              (argument is MethodInvocation &&
                  argument.methodName.name == 'select' &&
                  argument.target is SimpleIdentifier &&
                  (argument.target! as SimpleIdentifier).name == providerName),
        );
  }
}

final class _HermesStatusContractVisitor extends RecursiveAstVisitor<void> {
  bool hasBindingLookup = false;
  bool hasStoreSubscription = false;
  bool hasVisibleNotice = false;
  bool hasScopeRead = false;
  bool hasScopeListen = false;
  bool hasRichRepositoryWatch = false;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.methodName.name == 'loadConversationBinding') {
      hasBindingLookup = true;
    }
    if (node.methodName.name == '_HermesTransientStatusNotice') {
      hasVisibleNotice = true;
    }
    if (_isRefProviderCall(node, 'read', 'hermesChatScopeProvider')) {
      hasScopeRead = true;
    }
    if ((node.methodName.name == 'listen' ||
            node.methodName.name == 'listenManual') &&
        _isRefProviderCall(
          node,
          node.methodName.name,
          'hermesChatScopeProvider',
        )) {
      hasScopeListen = true;
    }
    if (_isRefProviderCall(
      node,
      'watch',
      'hermesRichMessengerRepositoryProvider',
    )) {
      hasRichRepositoryWatch = true;
    }
    final target = node.target;
    if (node.methodName.name == 'listen' && target is MethodInvocation) {
      final watchInvocation = target;
      final labels = watchInvocation.argumentList.arguments
          .whereType<NamedExpression>()
          .map((argument) => argument.name.label.name)
          .toSet();
      if (watchInvocation.methodName.name == 'watch' &&
          labels.contains('gatewayId') &&
          labels.contains('channelId')) {
        hasStoreSubscription = true;
      }
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (node.constructorName.type.toSource() ==
        '_HermesTransientStatusNotice') {
      hasVisibleNotice = true;
    }
    super.visitInstanceCreationExpression(node);
  }

  bool _isRefProviderCall(
    MethodInvocation node,
    String methodName,
    String providerName,
  ) {
    final target = node.target;
    return target is SimpleIdentifier &&
        target.name == 'ref' &&
        node.methodName.name == methodName &&
        node.argumentList.arguments.any(
          (argument) =>
              argument is SimpleIdentifier && argument.name == providerName,
        );
  }
}

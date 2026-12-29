// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../byoc/data/agent_setup_policy.dart';
import '../../../byoc/data/model_access_delivery.dart';
import '../../../byoc/data/model_access_evidence_provider.dart';
import '../../../byoc/domain/model_access_choice.dart';
import '../../../e2e/data/agent_credentials_provider.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../widgets/model_access_picker.dart';
import '../widgets/model_access_problem.dart';
import '../widgets/model_sign_in_card.dart';

/// Uses the exact approved "settings: add model access" composition.
class HermesModelAddPage extends ConsumerStatefulWidget {
  const HermesModelAddPage({required this.gatewayId, super.key});
  final String gatewayId;
  @override
  ConsumerState<HermesModelAddPage> createState() => _ModelAddPageState();
}

class _ModelAddPageState extends ConsumerState<HermesModelAddPage> {
  late final AgentCredentialsDiagnostic _diagnostics;

  @override
  void initState() {
    super.initState();
    _diagnostics = ref.read(agentCredentialsDiagnosticProvider);
  }

  ModelAccessDraft? _draft;
  ModelAccessDelivery? _delivery;
  String _key = '';
  AgentCredentialsFailure? _localFailure;
  bool _configured = false;
  bool _retryingDiscovery = false;

  Future<void> _retryDiscovery() async {
    if (_retryingDiscovery ||
        _delivery?.busy == true ||
        !ref.read(agentSetupOfferedProvider)) {
      return;
    }
    final catalogProvider = agentCredentialsProvidersProvider(widget.gatewayId);
    final catalog = ref.read(catalogProvider);
    final saved = ref.read(hasSavedAgentOpenRouterKeyProvider);
    if (catalog.isLoading || saved.isLoading) return;
    final watch = Stopwatch()..start();
    final requestId = newAgentCredentialsRequestId();
    setState(() => _retryingDiscovery = true);
    _log('model_access_add_retry', 'started', requestId: requestId);
    try {
      // Retry only failed reads. The unsent draft and successful discovery
      // remain owned by this page, including any pasted key.
      final reads = <Future<void>>[];
      if (catalog.hasError) {
        ref.invalidate(catalogProvider);
        reads.add(ref.read(catalogProvider.future).then((_) {}));
      }
      if (saved.hasError) {
        ref.invalidate(hasSavedAgentOpenRouterKeyProvider);
        reads.add(
          ref.read(hasSavedAgentOpenRouterKeyProvider.future).then((_) {}),
        );
      }
      await Future.wait(reads);
      _log(
        'model_access_add_retry',
        'ok',
        requestId: requestId,
        elapsed: watch.elapsed,
      );
      // log-hygiene: ignore _log reports through agentCredentialsDiagnosticProvider; failed providers retain the visible error.
    } on Object catch (error) {
      _log(
        'model_access_add_retry',
        'failed',
        error: error,
        requestId: requestId,
        elapsed: watch.elapsed,
      );
    } finally {
      if (mounted) setState(() => _retryingDiscovery = false);
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _connect({bool newCode = false}) async {
    final draft = _draft!;
    if (_delivery?.busy == true || !ref.read(agentSetupOfferedProvider)) return;
    if (_delivery != null &&
        (draft.provider.id != _delivery!.choice.provider ||
            draft.kind != _delivery!.choice.kind ||
            draft.modelId != _delivery!.choice.modelId ||
            draft.key.text.trim().isNotEmpty)) {
      await _delivery!.cancel();
      if (!mounted) return;
      _delivery!.removeListener(_changed);
      _delivery!.dispose();
      _delivery = null;
      _key = '';
    }
    _localFailure = null;
    final refresh = ref.read(
      agentCredentialsStatusRefresherProvider(widget.gatewayId),
    );
    if (_delivery == null) {
      final evidence = ref.read(
        modelAccessEvidenceWriterProvider(widget.gatewayId),
      );
      _key = draft.takeKey();
      _delivery = ModelAccessDelivery(
        client: ref.read(agentCredentialsClientProvider(widget.gatewayId)),
        choice: ModelAccessChoice(
          kind: draft.kind,
          provider: draft.provider.id,
          modelId: draft.modelId,
          requestId: newAgentCredentialsRequestId(),
          defaultRequestId: newAgentCredentialsRequestId(),
        ),
        readKey: () async => _key,
        onOutcome: (state, reason) => evidence.save(
          _delivery!.choice.complete(
            state: state,
            reason: reason?.wire,
            effectiveProvider: _delivery!.verification?.provider,
            effectiveModel: _delivery!.verification?.model,
            revision: _delivery!.verification?.credentialRevision,
          ),
        ),
        onDelivered: () async {
          _key = '';
          refresh();
        },
        // Only an agent that answered can be read again. After a lost
        // connection the reread would fail too and hide the loaded list.
        onLateFailure: (error) {
          if (modelAccessRereadFailures.contains(error.failure)) refresh();
        },
      )..addListener(_changed);
    }
    await _delivery!.deliver(newCode: newCode);
    if (!_delivery!.connected &&
        modelAccessRereadFailures.contains(_delivery!.failure)) {
      refresh();
    }
    if (!mounted || !_delivery!.connected) return;
    if (!_delivery!.warning) {
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.modelAccessApplied,
      );
    }
    Navigator.of(context).pop();
  }

  Future<void> _open(String operation, Uri uri) async {
    _log(operation, 'started');
    try {
      if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
        throw StateError('External launch rejected');
      }
      _log(operation, 'ok');
    } on Object catch (error) {
      _log(operation, 'failed', error: error);
      if (mounted) {
        setState(() => _localFailure = AgentCredentialsFailure.oauthFailed);
      }
    }
  }

  Future<void> _openSignIn() async {
    if (_delivery!.expired) {
      await _connect(newCode: true);
      return;
    }
    final uri = _delivery!.signInUri();
    if (uri != null) await _open('model_sign_in_open', uri);
  }

  Future<void> _copy() async {
    _log('model_sign_in_copy', 'started');
    try {
      await Clipboard.setData(ClipboardData(text: _delivery!.signIn!.userCode));
      _log('model_sign_in_copy', 'ok');
      if (mounted) {
        AppFeedback.success(
          context,
          AppLocalizations.of(context)!.copiedToClipboard,
        );
      }
    } on Object catch (error) {
      _log('model_sign_in_copy', 'failed', error: error);
      if (mounted) {
        setState(() => _localFailure = AgentCredentialsFailure.oauthFailed);
      }
    }
  }

  void _log(
    String operation,
    String outcome, {
    Object? error,
    String? requestId,
    Duration? elapsed,
  }) => _diagnostics(
    outcome == 'started'
        ? LogEvents.apiAgentCredentialsStarted
        : outcome == 'ok'
        ? LogEvents.apiAgentCredentialsOk
        : agentCredentialsFailureEvent(error),
    fields: {
      'operation': LogValue.token(operation),
      if (requestId != null)
        'requestId': LogValue.ref(LogRef.opaque(requestId)),
      if (elapsed != null) 'durationMs': LogValue.elapsed(elapsed),
      if (error != null) ...{
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : AppErrorCode.providerAuthenticationFailed,
        ),
        ...connectorRefusalFields(error),
      },
    },
  );

  @override
  void dispose() {
    final delivery = _delivery;
    delivery?.removeListener(_changed);
    if (delivery != null) {
      unawaited(delivery.cancel());
      delivery.dispose();
    }
    _key = '';
    _draft?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(agentSetupOfferedProvider)) return const SizedBox.shrink();
    ref.watch(agentCredentialsClientProvider(widget.gatewayId));
    final saved = ref.watch(hasSavedAgentOpenRouterKeyProvider);
    final catalog = ref.watch(
      agentCredentialsProvidersProvider(widget.gatewayId),
    );
    final providers = catalog.asData?.value ?? <AgentCredentialProvider>[];
    final subscriptions = ModelProviders.subscriptions
        .where(
          (p) => providers.any(
            (v) =>
                v.provider == p.id &&
                v.remoteOAuth &&
                v.authTypes.contains('oauth'),
          ),
        )
        .toList();
    final apiKeys = ModelProviders.apiKeys
        .where(
          (p) => providers.any(
            (v) => v.provider == p.id && v.authTypes.contains('api_key'),
          ),
        )
        .toList();
    final openRouter = providers.any(
      (p) => p.provider == 'openrouter' && p.authTypes.contains('api_key'),
    );
    if (!_configured &&
        saved.hasValue &&
        _draft?.hasSavedOpenRouterKey != saved.requireValue) {
      _draft?.dispose();
      _draft = null;
    }
    _draft ??= ModelAccessDraft(
      hasSavedOpenRouterKey: saved.asData?.value ?? false,
      selectedModel: ref.read(selectedModelProvider),
    )..addListener(_changed);
    final draft = _draft!;
    if (!_configured && catalog.hasValue && saved.hasValue) {
      _configured = true;
      draft.removeListener(_changed);
      if (subscriptions.isNotEmpty) draft.subscription = subscriptions.first;
      if (apiKeys.isNotEmpty) draft.apiKeyProvider = apiKeys.first;
      if (saved.requireValue && openRouter) {
        draft.kind = ModelAccessKind.savedOpenRouterKey;
      } else if (openRouter) {
        draft.kind = ModelAccessKind.openRouterKey;
      } else if (subscriptions.isNotEmpty) {
        draft.kind = ModelAccessKind.subscription;
      } else if (apiKeys.isNotEmpty) {
        draft.kind = ModelAccessKind.apiKey;
      }
      draft.addListener(_changed);
    }
    final l = AppLocalizations.of(context)!;
    final error = catalog.error ?? saved.error;
    if (error != null) {
      _log('model_access_add_load', 'failed', error: error);
    }
    final failure =
        _localFailure ??
        _delivery?.failure ??
        (error is AgentCredentialsException
            ? error.failure
            : error != null
            ? AgentCredentialsFailure.unreachable
            : null);
    final busy = _delivery?.busy == true;
    return SettingsScaffold(
      title: l.hermesModelAdd,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(
          top: AppSpacing.l,
          bottom: AppSpacing.xl,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (failure != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: AppCallout(
                  tone: _delivery?.warning == true
                      ? CalloutTone.warning
                      : CalloutTone.error,
                  icon: AppIcons.errorOutline,
                  message: modelAccessProblemText(
                    l,
                    failure,
                    draft.provider.name,
                  ),
                ),
              ),
            if (error != null || _retryingDiscovery)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.l,
                  vertical: AppSpacing.m,
                ),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: IntrinsicWidth(
                    child: AppDialogButton(
                      key: const ValueKey('hermes-model-discovery-retry'),
                      label: l.retry,
                      variant: AppDialogButtonVariant.ghost,
                      onPressed:
                          _retryingDiscovery ||
                              busy ||
                              catalog.isLoading ||
                              saved.isLoading
                          ? null
                          : () => unawaited(_retryDiscovery()),
                    ),
                  ),
                ),
              ),
            ModelAccessPicker(
              draft: draft,
              subscriptions: subscriptions,
              apiKeys: apiKeys,
              openRouterAvailable: openRouter,
              enabled: !busy && _configured,
              onGetKey: () => unawaited(
                _open('model_get_key', Uri.parse('https://openrouter.ai/keys')),
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: CtaButton(
                key: const ValueKey('hermes-model-connect'),
                label: l.hermesModelConnect,
                busy: busy,
                onPressed:
                    !busy &&
                        _configured &&
                        (openRouter ||
                            subscriptions.isNotEmpty ||
                            apiKeys.isNotEmpty) &&
                        (draft.complete ||
                            (_delivery != null &&
                                _delivery!.choice.kind == draft.kind &&
                                _delivery!.choice.provider ==
                                    draft.provider.id &&
                                _delivery!.choice.modelId == draft.modelId &&
                                _key.isNotEmpty))
                    ? () => unawaited(_connect())
                    : null,
              ),
            ),
            if (_delivery?.signIn case final signIn?) ...[
              const SizedBox(height: AppSpacing.m),
              ModelSignInCard(
                provider: draft.provider.name,
                code: signIn.userCode,
                expiresInMinutes:
                    (signIn.expiresAt.difference(DateTime.now()).inSeconds / 60)
                        .ceil()
                        .clamp(0, 999),
                expired: _delivery!.expired,
                onOpenPage: () => unawaited(_openSignIn()),
                onCopyCode: () => unawaited(_copy()),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

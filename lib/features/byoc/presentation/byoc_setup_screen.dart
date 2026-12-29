// SPDX-License-Identifier: MIT
import '../../../core/navigation/app_routes.dart';
import 'package:go_router/go_router.dart';
import '../../chat/domain/engine_ref.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/page_transitions.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/theme.dart' show AppButtonStyles;
import '../../../core/config/typography.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/widgets/section_header.dart';
import '../../../l10n/app_localizations.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../shared/utils/app_overlays.dart';
import '../../../shared/widgets/app_feedback.dart';
import '../../../shared/widgets/capability_tag.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../shared/widgets/open_rail/kit/note.dart';
import '../../../shared/widgets/open_rail/kit/option_card.dart';
import '../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../e2e/presentation/pairing_page.dart';
import '../../support/presentation/widgets/contact_developer_sheet.dart';
import '../../models/data/repositories/model_repository.dart';
import '../../settings/presentation/widgets/dialog_primitives.dart';
import '../../settings/presentation/widgets/settings_card.dart';
import '../../settings/presentation/widgets/settings_scaffold.dart';
import '../data/byoc_setup_controller.dart';
import '../../hermes/presentation/screens/hermes_model_access_page.dart';
import '../data/agent_setup_policy.dart';
import '../../e2e/data/agent_credentials_provider.dart';
import '../../hermes/presentation/widgets/model_access_picker.dart';
import '../../hermes/presentation/widgets/model_sign_in_card.dart';
import '../../hermes/presentation/widgets/model_access_problem.dart';
import '../domain/byoc_setup.dart';
import '../domain/model_access_choice.dart';
import 'byoc_setup_forms.dart';

/// Initial destination for a fresh setup; a saved operation always resumes.
enum ByocSetupEntry { any, cloud }

/// Guided, account-scoped setup. The host retains [controller] across routes.
///
/// Open Rail layout: one column of settings-width content per stage, a
/// three-step header (connect account → choose server → create) on the cloud
/// path, and the stage's primary action inline after the facts it commits to,
/// so the monthly price is always read before "Create server".
class ByocSetupScreen extends ConsumerStatefulWidget {
  const ByocSetupScreen({
    super.key,
    required this.controller,
    required this.onConversations,
    this.entry = ByocSetupEntry.any,
  });
  final ByocSetupController controller;
  final VoidCallback onConversations;
  final ByocSetupEntry entry;

  @override
  ConsumerState<ByocSetupScreen> createState() => _ByocSetupScreenState();
}

class _ByocSetupScreenState extends ConsumerState<ByocSetupScreen>
    with WidgetsBindingObserver {
  ByocSetupController get model => widget.controller;
  SetupProblem? _launchFailure;
  final _scroll = ScrollController();
  final _problemKey = GlobalKey();
  SetupProblem? _lastFailure;
  AgentCredentialsFailure? _lastDeliveryFailure;
  late SetupStage _stage;
  ModelAccessDraft? _draft;
  void _stageChanged() {
    if (_stage != model.stage) {
      _stage = model.stage;
      _launchFailure = null;
      // Reset the old step before revealing the new step's action error.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
      });
    }
    final deliveryFailure = model.modelDelivery?.failure;
    if (_lastFailure != model.failure ||
        _lastDeliveryFailure != deliveryFailure) {
      _lastFailure = model.failure;
      _lastDeliveryFailure = deliveryFailure;
      if (model.failure != null || deliveryFailure != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final callout = _problemKey.currentContext;
          if (!mounted || callout == null) return;
          unawaited(
            Scrollable.ensureVisible(
              callout,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
              duration: AppMotion.accessible(context, AppMotion.standard),
              curve: AppMotion.easeOut,
            ),
          );
          AppLogger.instance.event(
            LogEvents.uiByocErrorObserved,
            fields: {
              'state': LogValue.token('revealed'),
              'stage': LogValue.token(model.stage.name),
            },
          );
        });
      }
    }
  }

  AppLocalizations get l => AppLocalizations.of(context)!;

  @override
  void initState() {
    super.initState();
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('byoc_setup'),
        'state': LogValue.token('started'),
      },
    );
    WidgetsBinding.instance.addObserver(this);
    _stage = model.stage;
    model.addListener(_stageChanged);
    if (ref.read(agentSetupOfferedProvider) &&
        (model.stage == SetupStage.loading ||
            model.stage == SetupStage.cancelled)) {
      unawaited(model.initialize());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    model.removeListener(_stageChanged);
    _draft?.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ByocSetupScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == model) return;
    oldWidget.controller.removeListener(_stageChanged);
    model.addListener(_stageChanged);
    _stage = model.stage;
    _launchFailure = null;
    _lastFailure = null;
    _lastDeliveryFailure = null;
    if (ref.read(agentSetupOfferedProvider) &&
        (model.stage == SetupStage.loading ||
            model.stage == SetupStage.cancelled)) {
      unawaited(model.initialize());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !model.busy &&
        model.bootstrapFailure == null &&
        (!model.needsToken || model.awaitingConnector) &&
        model.stage == SetupStage.create) {
      unawaited(model.resume());
    }
  }

  void _linkEvent(
    String state, {
    Object? error,
    String operation = 'byoc_external_link',
  }) {
    AppLogger.instance.event(
      error == null
          ? LogEvents.apiHermesPathObserved
          : LogEvents.uiActionFailed,
      fields: {
        'operation': LogValue.token(operation),
        'state': LogValue.token(state),
        if (error != null) 'causeType': LogValue.errorType(error),
        if (error != null)
          'errorCode': LogValue.errorCode(AppErrorCode.byocUnknown),
      },
    );
  }

  Future<void> _open(
    String url, {
    String operation = 'byoc_external_link',
  }) async {
    _linkEvent('started', operation: operation);
    try {
      final opened = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
      if (!opened) {
        _linkEvent(
          'failed',
          operation: operation,
          error: StateError('External launch rejected'),
        );
      }
      if (opened) _linkEvent('ok', operation: operation);
      if (!opened && mounted) {
        setState(() => _launchFailure = SetupProblem.unknown);
      }
    } on Object catch (error) {
      _linkEvent('failed', operation: operation, error: error);
      if (mounted) setState(() => _launchFailure = SetupProblem.unknown);
    }
  }

  void _pair() => Navigator.of(context).push<void>(
    platformPageRoute(
      builder: (_) => E2ePairingPage(onPaired: widget.onConversations),
    ),
  );

  void _recoveryChoice(String choice) => AppLogger.instance.event(
    LogEvents.uiByocRecoveryObserved,
    fields: {'choice': LogValue.token(choice)},
  );

  Future<void> _cancel({bool retry = false}) async {
    final bigger = model.bootstrapFailure?.needsBiggerServer == true;
    if (model.bootstrapFailure != null) {
      _recoveryChoice(
        retry ? (bigger ? 'delete_resize' : 'delete_retry') : 'delete_only',
      );
    }
    final needsToken = model.needsToken;
    final token = await showAppDialog<String>(
      context: context,
      builder: (context) => _ByocDeleteDialog(
        needsToken: needsToken,
        providerName: model.providerName,
      ),
    );
    if (token == null || !mounted) return;
    if (retry) {
      await model.deleteAndRetry(
        bigger: bigger,
        token: needsToken ? token : null,
      );
    } else if (needsToken) {
      await model.deleteWithToken(token);
    } else {
      await model.cancel(confirmed: true);
    }
  }

  @override
  Widget build(BuildContext context) => !ref.watch(agentSetupOfferedProvider)
      ? const SizedBox.shrink()
      : ListenableBuilder(
          listenable: model,
          builder: (context, _) => SettingsScaffold(
            title: l.byocTitle,
            child: SizedBox.expand(
              child: SingleChildScrollView(
                controller: _scroll,
                padding: EdgeInsets.only(
                  top: AppSpacing.l,
                  bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
                ),
                child: Align(
                  alignment: AlignmentDirectional.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: AppLayout.contentMax,
                    ),
                    child: FocusTraversalGroup(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!_stepped)
                            ?_problem(action: _launchFailure == null),
                          if (_stepped && _launchFailure != null)
                            ?_problem(action: false),
                          ..._body(),
                          if (model.resource != null) ..._details(),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

  bool get _stepped =>
      model.stage == SetupStage.token ||
      model.stage == SetupStage.model ||
      model.stage == SetupStage.plan ||
      model.stage == SetupStage.create;

  Widget? _problem({bool action = true}) {
    final delivery = model.modelDelivery;
    if (action && delivery?.failure != null) {
      final failure = delivery!.failure!;
      return Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppSpacing.m,
        ),
        key: _problemKey,
        child: Semantics(
          liveRegion: true,
          child: AppCallout(
            tone: delivery.warning ? CalloutTone.warning : CalloutTone.error,
            icon: AppIcons.errorOutline,
            message: modelAccessProblemText(l, failure, _modelProvider.name),
          ),
        ),
      );
    }
    return switch (action ? model.failure : _launchFailure) {
      null => null,
      final problem => Padding(
        key: action ? _problemKey : null,
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppSpacing.m,
        ),
        child: Semantics(
          liveRegion: true,
          child: AppCallout(
            tone: CalloutTone.error,
            icon: AppIcons.errorOutline,
            title: switch (problem) {
              SetupProblem.relayLimit => l.byocRelayLimitTitle,
              SetupProblem.relayUnavailable => l.byocRelayUnavailableTitle,
              SetupProblem.bootstrap => switch (model.bootstrapFailure!.stage) {
                SetupBootstrapStage.swap => l.byocBootFailedSwap,
                SetupBootstrapStage.install => l.byocBootFailedInstall,
                SetupBootstrapStage.gatewayEnrollment =>
                  l.byocBootFailedConnect,
                SetupBootstrapStage.other => l.byocBootFailedOther,
              },
              _ => null,
            },
            message: problem == SetupProblem.bootstrap
                ? switch (model.bootstrapFailure!.code) {
                    SetupBootstrapCode.outOfMemory => l.byocBootReasonMemory,
                    SetupBootstrapCode.diskFull => l.byocBootReasonDisk,
                    SetupBootstrapCode.downloadFailed =>
                      l.byocBootReasonDownload,
                    SetupBootstrapCode.timedOut => l.byocBootReasonTimedOut,
                    SetupBootstrapCode.other => l.byocBootReasonOther,
                  }
                : byocProblemText(l, problem, provider: model.providerName),
          ),
        ),
      ),
    };
  }

  ModelProvider get _modelProvider =>
      modelProviderNamed(model.modelChoice?.provider ?? 'openrouter');

  EdgeInsetsGeometry get _gutter =>
      const EdgeInsets.symmetric(horizontal: AppSpacing.l);

  Widget _padded(Widget child) => Padding(padding: _gutter, child: child);

  List<Widget> _body() => switch (model.stage) {
    SetupStage.loading => [
      const SizedBox(height: AppSpacing.xl),
      Center(child: PixelHopIndicator(label: l.loading)),
      if (!model.busy) ...[
        const SizedBox(height: AppSpacing.m),
        Center(
          child: TextButton(
            style: byocTouchButtonStyle,
            onPressed: model.initialize,
            child: Text(l.retry),
          ),
        ),
      ],
    ],
    SetupStage.choose => [
      OpenRailNote(l.byocIntro),
      SectionHeader(label: l.byocCreateServer),
      _padded(
        OptionCard(
          key: const ValueKey('byoc-choose-hetzner'),
          icon: AppIcons.cloud,
          title: 'Hetzner',
          trailing: SizedBox.square(
            dimension: 24,
            child: Center(
              child: Icon(
                AppIcons.chevronRight,
                size: 18,
                color: context.chroma.textTertiary,
              ),
            ),
          ),
          description: l.byocHetznerDescription,
          tags: [
            CapabilityTag(
              label: l.byocRecommended,
              variant: CapabilityTagVariant.accent,
            ),
          ],
          onTap: model.busy ? null : () => model.choose(CloudChoice.hetzner),
        ),
      ),
      const SizedBox(height: AppSpacing.s),
      _padded(
        OptionCard(
          key: const ValueKey('byoc-choose-digitalocean'),
          icon: AppIcons.cloud,
          title: 'DigitalOcean',
          trailing: SizedBox.square(
            dimension: 24,
            child: Center(
              child: Icon(
                AppIcons.chevronRight,
                size: 18,
                color: context.chroma.textTertiary,
              ),
            ),
          ),
          description: l.byocDigitalOceanDescription,
          onTap: model.busy
              ? null
              : () => model.choose(CloudChoice.digitalOcean),
        ),
      ),
      SectionHeader(label: l.byocOwnServerSection),
      _padded(
        OptionCard(
          key: const ValueKey('byoc-choose-existing'),
          icon: AppIcons.server,
          title: l.byocHaveServer,
          trailing: SizedBox.square(
            dimension: 24,
            child: Center(
              child: Icon(
                AppIcons.chevronRight,
                size: 18,
                color: context.chroma.textTertiary,
              ),
            ),
          ),
          description: l.byocHaveServerDescription,
          onTap: model.busy
              ? null
              : () {
                  AppLogger.instance.event(
                    LogEvents.apiHermesPathObserved,
                    fields: {
                      'operation': LogValue.token('byoc_choice'),
                      'choice': LogValue.token('existing_server_pairing'),
                    },
                  );
                  _pair();
                },
        ),
      ),
    ],
    SetupStage.token => [
      ByocStepHeader(step: 1, title: l.byocStepToken(model.providerName)),
      ..._token(),
    ],
    SetupStage.model => _modelStep(),
    SetupStage.plan => [
      ByocStepHeader(step: 3, title: l.byocStepPlan),
      ByocPlanForm(model: model),
      const SizedBox(height: AppSpacing.l),
      ?_problem(),
      _padded(
        CtaButton(
          key: const ValueKey('byoc-confirm-create'),
          label: l.byocConfirmCreate,
          busy: model.busy,
          onPressed: model.busy
              ? null
              : () => unawaited(model.confirmCreate(confirmed: true)),
        ),
      ),
      if (!model.hasSavedPlan) _backLink(),
    ],
    SetupStage.create => [
      ByocStepHeader(step: 4, title: l.byocStepCreate),
      ByocProgressSteps(
        progress: model.bootstrapFailure == null
            ? model.progress
            : switch (model.bootstrapFailure!.stage) {
                SetupBootstrapStage.swap => SetupProgress.booting,
                SetupBootstrapStage.install ||
                SetupBootstrapStage.gatewayEnrollment => SetupProgress.waiting,
                SetupBootstrapStage.other => model.progress,
              },
        active:
            model.bootstrapFailure == null && (model.busy || model.deleting),
        failed:
            model.failure ??
            (model.modelDelivery?.failure != null &&
                    model.modelDelivery?.warning != true
                ? SetupProblem.unknown
                : null),
        model: model.modelDelivery?.connected == true
            ? ByocModelProgress.connected
            : model.needsModelAccess
            ? ByocModelProgress.connecting
            : ByocModelProgress.pending,
      ),
      if (model.modelDelivery?.signIn case final signIn?) ...[
        const SizedBox(height: AppSpacing.m),
        ModelSignInCard(
          provider: _modelProvider.name,
          code: signIn.userCode,
          expiresInMinutes:
              (signIn.expiresAt.difference(DateTime.now()).inSeconds / 60)
                  .ceil()
                  .clamp(0, 999),
          expired: model.modelDelivery!.expired,
          onOpenPage: () => unawaited(_openSignIn()),
          onCopyCode: () => unawaited(_copySignIn()),
        ),
      ],
      const SizedBox(height: AppSpacing.l),
      if (model.bootstrapFailure != null) ...[
        ?_problem(),
        _padded(
          CtaButton(
            key: const ValueKey('byoc-delete-retry'),
            label: model.bootstrapFailure!.needsBiggerServer
                ? l.byocDeleteAndResize
                : l.byocDeleteAndRetry,
            icon: AppIcons.refresh,
            busy: model.deleting,
            onPressed: model.busy || model.deleting
                ? null
                : () => unawaited(_cancel(retry: true)),
          ),
        ),
        _padded(
          TextButton(
            style: byocTouchButtonStyle,
            onPressed: () {
              _recoveryChoice('send_report');
              unawaited(
                showContactDeveloperSheet(
                  context: context,
                  initialAttachDiagnostics: true,
                ),
              );
            },
            child: Text(l.byocSendReport),
          ),
        ),
      ] else if (model.needsToken && !model.needsModelAccess)
        ..._token()
      else ...[
        ?_problem(),
        if (!model.busy && !model.deleting)
          _padded(
            CtaButton(
              key: const ValueKey('byoc-retry'),
              label: l.retry,
              icon: AppIcons.refresh,
              onPressed: () => unawaited(model.resume()),
            ),
          ),
      ],
    ],
    SetupStage.done => [
      StateCard(
        key: const ValueKey('byoc-done'),
        margin: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppSpacing.l,
        ),
        icon: AppIcons.check,
        tone: StateCardTone.ok,
        title: l.byocDone,
        subtitle: l.byocDoneSubtitleModel(_modelProvider.name),
      ),
      if (model.readyWithModelWarning)
        _padded(
          AppCallout(
            key: const ValueKey('byoc-model-warning'),
            tone: CalloutTone.warning,
            icon: AppIcons.warningAmber,
            message: modelVerificationWarningText(
              l,
              reason: model.modelChoice?.verificationReason,
              provider: _modelProvider.name,
              restartFailed:
                  model.modelState == ModelAccessState.savedRestartFailed,
            ),
          ),
        ),
      if (model.readyWithModelWarning) const SizedBox(height: AppSpacing.m),
      _padded(
        CtaButton(
          key: const ValueKey('byoc-start-chatting'),
          label: l.byocStartChatting,
          onPressed: () {
            final router = GoRouter.of(context);
            final route = NewChatRoute(
              agentEngine: HermesEngine(
                gatewayId: 'gw-byoc-${model.operationId!}',
              ),
              autofocus: true,
            );
            widget.onConversations();
            router.go(route.location);
          },
        ),
      ),
      if (model.readyWithModelWarning)
        _padded(
          TextButton(
            style: byocTouchButtonStyle,
            onPressed: () async {
              await Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => HermesModelAccessPage(
                    gatewayId: 'gw-byoc-${model.operationId!}',
                  ),
                ),
              );
              if (mounted) await model.initialize();
            },
            child: Text(l.modelVerifyFixAction),
          ),
        ),
    ],
    SetupStage.cancelled => [
      StateCard(
        key: const ValueKey('byoc-cancelled'),
        margin: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppSpacing.l,
        ),
        icon: AppIcons.deleteOutline,
        tone: StateCardTone.acc,
        title: l.byocCancelled,
      ),
      _padded(
        CtaButton(
          label: l.conversations,
          variant: CtaVariant.secondary,
          onPressed: widget.onConversations,
        ),
      ),
    ],
  };

  List<Widget> _modelStep() {
    final saved = ref.watch(hasSavedAgentOpenRouterKeyProvider);
    final hasKey = saved.asData?.value ?? false;
    if (_draft == null || _draft!.hasSavedOpenRouterKey != hasKey) {
      _draft?.dispose();
      _draft = ModelAccessDraft(
        hasSavedOpenRouterKey: hasKey,
        selectedModel: ref.read(selectedModelProvider),
      );
    }
    final draft = _draft!;
    return [
      ByocStepHeader(step: 2, title: l.byocStepModel),
      ModelAccessPicker(
        draft: draft,
        enabled: saved.hasValue && !model.busy,
        onGetKey: () => unawaited(_open('https://openrouter.ai/keys')),
      ),
      const SizedBox(height: AppSpacing.l),
      ?_problem(),
      _padded(
        ListenableBuilder(
          listenable: draft,
          builder: (context, _) => CtaButton(
            key: const ValueKey('byoc-model-continue'),
            label: l.continueButton,
            onPressed: saved.hasValue && draft.complete && !model.busy
                ? () => unawaited(
                    model.selectModelAccess(
                      kind: draft.kind,
                      providerId: draft.provider.id,
                      modelId: draft.modelId,
                      key: draft.takeKey(),
                    ),
                  )
                : null,
          ),
        ),
      ),
      _backLink(),
    ];
  }

  Future<void> _openSignIn() async {
    if (model.modelDelivery!.expired) {
      await model.resume();
      return;
    }
    final uri = model.modelDelivery!.signInUri();
    if (uri != null) {
      await _open(uri.toString(), operation: 'model_sign_in_open');
    }
  }

  Future<void> _copySignIn() async {
    _linkEvent('started', operation: 'model_sign_in_copy');
    try {
      await Clipboard.setData(
        ClipboardData(text: model.modelDelivery!.signIn!.userCode),
      );
      _linkEvent('ok', operation: 'model_sign_in_copy');
      if (mounted) AppFeedback.success(context, l.copiedToClipboard);
    } on Object catch (error) {
      _linkEvent('failed', operation: 'model_sign_in_copy', error: error);
      if (mounted) setState(() => _launchFailure = SetupProblem.unknown);
    }
  }

  List<Widget> _token() => [
    OpenRailNote(l.byocTokenHelp),
    _padded(
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton.icon(
          key: const ValueKey('byoc-token-page'),
          style: byocTouchButtonStyle,
          onPressed: () => unawaited(_open(model.tokenUrl)),
          icon: const Icon(AppIcons.openInNew, size: 16),
          label: Text(l.byocTokenPage),
        ),
      ),
    ),
    const SizedBox(height: AppSpacing.s),
    ByocTokenForm(model: model, problem: _problem()),
    if (!model.hasSavedPlan) _backLink(),
  ];

  Widget _backLink() => Padding(
    padding: const EdgeInsets.only(top: AppSpacing.s),
    child: Center(
      child: TextButton(
        key: const ValueKey('byoc-back'),
        style: byocTouchButtonStyle,
        onPressed: model.busy ? null : model.back,
        child: Text(l.back),
      ),
    ),
  );

  /// Everything needed to find and remove what was created, even when the
  /// app cannot finish: names and IDs in mono, the console, and deletion.
  List<Widget> _details() => [
    SectionHeader(label: l.byocServerDetails),
    SettingsCard(
      children: [
        ByocDetailRow(label: l.byocDetailName, value: model.resource!),
        ByocDetailRow(label: l.byocDetailServer, value: model.serverId ?? '—'),
        ByocDetailRow(
          label: l.byocDetailFirewall,
          value: model.firewallId ?? '—',
        ),
      ],
    ),
    if (model.stage != SetupStage.cancelled) ...[
      // Billing advice belongs to an unfinished setup; a ready server is
      // simply running, and its details stay for reference.
      if (model.stage != SetupStage.done)
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            0,
          ),
          child: Text(
            l.byocCleanupHelp,
            style: AppTypography.note.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
        ),
      _padded(
        Wrap(
          spacing: AppSpacing.s,
          children: [
            TextButton.icon(
              key: const ValueKey('byoc-console'),
              style: byocTouchButtonStyle,
              onPressed: () => unawaited(_open(model.consoleUrl)),
              icon: const Icon(AppIcons.openInNew, size: 16),
              label: Text(l.byocCloudAccount),
            ),
            if (model.canDelete)
              TextButton.icon(
                key: const ValueKey('byoc-delete'),
                style: TextButton.styleFrom(
                  foregroundColor: context.chroma.danger,
                ).merge(byocTouchButtonStyle),
                onPressed: model.deleting ? null : () => unawaited(_cancel()),
                icon: const Icon(AppIcons.deleteOutline, size: 16),
                label: Text(
                  model.deleting ? l.byocDeleting : l.byocDeleteServer,
                ),
              ),
          ],
        ),
      ),
    ],
  ];
}

class _ByocDeleteDialog extends StatefulWidget {
  const _ByocDeleteDialog({
    required this.needsToken,
    required this.providerName,
  });

  final bool needsToken;
  final String providerName;

  @override
  State<_ByocDeleteDialog> createState() => _ByocDeleteDialogState();
}

class _ByocDeleteDialogState extends State<_ByocDeleteDialog> {
  final _token = TextEditingController();

  @override
  void dispose() {
    _token.clear();
    _token.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return AppDialog(
      title: l.byocDeleteServer,
      body: widget.needsToken
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(l.byocDeleteConfirm),
                const SizedBox(height: AppSpacing.m),
                TextField(
                  key: const ValueKey('byoc-delete-token'),
                  controller: _token,
                  decoration: InputDecoration(
                    labelText: l.byocTokenLabel,
                    helperText: l.byocDeleteTokenHelp(widget.providerName),
                  ),
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  autofillHints: const [],
                  textDirection: TextDirection.ltr,
                  style: AppTypography.mono.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ],
            )
          : Text(l.byocDeleteConfirm),
      actions: [
        TextButton(
          style: byocTouchButtonStyle,
          onPressed: () => Navigator.pop(context),
          child: Text(l.cancel),
        ),
        FilledButton(
          style: AppButtonStyles.danger(context.chroma)
              .copyWith(
                textStyle: Theme.of(context).filledButtonTheme.style?.textStyle,
              )
              .merge(byocTouchButtonStyle),
          onPressed: widget.needsToken && _token.text.trim().isEmpty
              ? null
              : () => Navigator.pop(context, _token.text.trim()),
          child: Text(l.delete),
        ),
      ],
    );
  }
}

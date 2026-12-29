// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/layout_class.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/database/database.dart';
import '../../../../../core/database/tables.dart' show MessageStatus;
import '../../../../../core/utils/haptic_helper.dart';
import '../../../../../core/utils/markdown_plain_text.dart';
import '../../../../../core/widgets/interactive.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../../settings/data/providers/ai_transfer_review_provider.dart';
import '../../../../settings/presentation/widgets/privacy/ai_transfer_review.dart';
import '../../../../support/domain/developer_contact.dart';
import '../../../../support/presentation/widgets/contact_developer_sheet.dart';
import '../../../data/providers/chat_service_providers.dart';
import '../../../data/providers/chat_utility_providers.dart';
import '../../../domain/agent_message_metadata.dart';
import '../../../domain/ui_blocks/ui_blocks_plain_text.dart';
import '../audio_message_player.dart';
import '../message_bubble.dart' show MessageBubble;
import 'read_aloud_equalizer.dart';
import 'copy_morph_icon.dart';
import 'message_share_sheet.dart';

/// Action button row that appears beneath every message bubble.
///
/// Renders Edit (user), Regenerate (assistant), Read (assistant), Copy, Share,
/// Report (assistant), and Info actions using the shared [Interactive] action
/// style. Read drives two TTS paths:
/// cloud generation with progress polling and an inline [AudioMessagePlayer]
/// playback, falling back to device TTS when cloud generation returns null.
/// Info opens an app dialog showing either response token/cost stats
/// (assistant) or the request metadata snapshot (user). All ephemeral UI
/// state (progress text, timers, inline player path) lives in setState —
/// per the project's setState-vs-Riverpod guideline for transient widget
/// state.
class MessageActions extends ConsumerStatefulWidget {
  final Message message;
  final ColorScheme colorScheme;
  final bool isUser;
  final String? contentOverride;
  final VoidCallback? onEdit;
  final VoidCallback? onRegenerate;

  /// Uses the host's confirmation and sync-aware message deletion.
  final VoidCallback? onDelete;

  /// Empty replies and attachment placeholders only expose message deletion.
  final bool showContentActions;

  /// Keeps Report available on an AI reply that has no text to act on (for
  /// example a generated picture); store rules require it for AI content.
  final bool showReport;

  const MessageActions({
    super.key,
    required this.message,
    required this.colorScheme,
    required this.isUser,
    this.contentOverride,
    this.onEdit,
    this.onRegenerate,
    this.onDelete,
    this.showContentActions = true,
    this.showReport = false,
  });

  /// Format model ID into a readable name (shared utility).
  ///
  /// Strips the provider prefix (`openai/`, `google/`), drops version
  /// suffixes after `:`, and title-cases hyphen-separated segments so
  /// `openai/gpt-4o-mini-preview` becomes `Gpt 4o Mini Preview`.
  static String formatModelName(String modelId) => _formatModelName(modelId);

  @override
  ConsumerState<MessageActions> createState() => _MessageActionsState();
}

class _MessageActionsState extends ConsumerState<MessageActions> {
  bool _isDeviceTtsSpeaking = false;
  bool _isLoadingAudio = false;
  String _progressText = '';
  Timer? _progressTimer;
  String? _ttsFilePath;
  bool _copied = false;
  Timer? _copyRevert;
  int _speechEpoch = 0;
  CloudTtsGeneration? _speechGeneration;

  String get _effectiveContent =>
      widget.contentOverride ?? widget.message.content;

  String _readableContent({
    UiPlainTextStyle style = UiPlainTextStyle.markdown,
  }) {
    if (widget.isUser) return _effectiveContent;
    return readableUiAnswer(
      context,
      _effectiveContent,
      style: style,
      isStreaming: widget.message.status == MessageStatus.streaming,
    );
  }

  void _invalidateSpeech() {
    _speechEpoch += 1;
    _speechGeneration?.cancel();
    _speechGeneration = null;
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  @override
  void didUpdateWidget(covariant MessageActions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id ||
        oldWidget.message.content != widget.message.content ||
        oldWidget.contentOverride != widget.contentOverride) {
      _invalidateSpeech();
      _isLoadingAudio = false;
      _isDeviceTtsSpeaking = false;
      _progressText = '';
      _ttsFilePath = null;
    }
  }

  @override
  void dispose() {
    _invalidateSpeech();
    _copyRevert?.cancel();
    super.dispose();
  }

  void _startProgressPolling(
    CloudTtsGeneration owner,
    bool Function() current,
  ) {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (!current()) {
        _progressTimer?.cancel();
        _progressTimer = null;
        return;
      }
      if (!owner.isGenerating) {
        _progressTimer?.cancel();
        _progressTimer = null;
        setState(() => _progressText = '');
        return;
      }
      final pct = owner.progressPercent;
      if (pct > 0) setState(() => _progressText = '${pct.round()}%');
    });
  }

  Future<void> _toggleSpeech() async {
    if (_ttsFilePath != null) {
      setState(() => _ttsFilePath = null);
      return;
    }
    if (_isLoadingAudio || _isDeviceTtsSpeaking) {
      _invalidateSpeech();
      setState(() {
        _isLoadingAudio = false;
        _isDeviceTtsSpeaking = false;
        _progressText = '';
      });
      return;
    }

    final epoch = ++_speechEpoch;
    final ttsService = ref.read(cloudTtsServiceProvider);
    final messageId = widget.message.id;
    final source = _effectiveContent;
    final content = _readableContent(style: UiPlainTextStyle.plain);
    bool callerCurrent() =>
        mounted &&
        epoch == _speechEpoch &&
        widget.message.id == messageId &&
        _effectiveContent == source &&
        identical(ref.read(cloudTtsServiceProvider), ttsService);

    final owner = ttsService.beginGeneration();
    _speechGeneration = owner;
    bool preparing() =>
        callerCurrent() &&
        identical(_speechGeneration, owner) &&
        !owner.isCancelled;
    bool current() => preparing() && owner.isCurrent;
    setState(() {
      _isLoadingAudio = true;
      _progressText = '';
    });
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final helpers = container.read(helperModelSettingsProvider);
      final key = helpers.audioPlaybackModelKey;
      PrivacyPolicyRequest? policy;
      if (helpers.audioPlaybackEnabled &&
          key != null &&
          key.startsWith('openRouter:')) {
        policy = await captureChatSpeechPrivacyPolicy(
          container,
          ownerIsCurrent: preparing,
        );
        if (!mounted || !preparing()) return;
        policy.requireCurrent();
        if (container.read(aiTransferConsentApplePlatformProvider)) {
          final reviewPolicy = policy;
          final allowed = await reviewAiTransfers(
            context,
            container,
            [
              AiTransferReviewRequest(
                modelKey: key,
                purpose: AiTransferPurpose.speech,
                data: const {AiTransferData.text, AiTransferData.instructions},
                zdr: reviewPolicy.zdrEnabled,
              ),
            ],
            callerIsCurrent: () =>
                preparing() &&
                reviewPolicy.isCurrent &&
                identical(container.read(helperModelSettingsProvider), helpers),
          );
          if (!allowed || !preparing()) {
            owner.cancel();
            return;
          }
        }
        policy.requireCurrent();
      }
      if (!preparing()) return;
      _startProgressPolling(owner, current);
      var cloudRefused = false;
      final filePath = await ttsService.generateAudio(
        content,
        messageId: messageId,
        generation: owner,
        privacyPolicy: policy,
        onCloudRefused: () => cloudRefused = true,
      );
      if (!current()) return;
      _progressTimer?.cancel();
      _progressTimer = null;
      if (filePath != null) {
        setState(() {
          _isLoadingAudio = false;
          _ttsFilePath = filePath;
          _progressText = '';
        });
        return;
      }

      // A cancelled or replaced cloud request never starts a device fallback.
      if (cloudRefused && mounted) {
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.readAloudCloudRefused,
        );
      }
      await ttsService.speakWithLocalTts(content, generation: owner);
      if (!current()) return;
      setState(() {
        _isLoadingAudio = false;
        _isDeviceTtsSpeaking = true;
      });
      while (current() && ttsService.isLocalTtsSpeaking(generation: owner)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } catch (error, stackTrace) {
      owner.cancel();
      AppLogger.instance.event(
        LogEvents.uiCloudSpeechGenerateFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && epoch == _speechEpoch) {
        AppFeedback.error(context, AppLocalizations.of(context)!.unknownError);
      }
    } finally {
      if (mounted &&
          epoch == _speechEpoch &&
          identical(_speechGeneration, owner)) {
        _progressTimer?.cancel();
        _progressTimer = null;
        setState(() {
          _isDeviceTtsSpeaking = false;
          _isLoadingAudio = false;
          _progressText = '';
        });
      }
    }
  }

  Future<void> _copyToClipboard(BuildContext targetContext) async {
    HapticHelper.light();
    final content = _readableContent();
    final clipboardService = ref.read(chatClipboardControllerProvider);

    // For image messages, copy only the clean text (not base64/URLs)
    final imageUrl = MessageBubble.extractImageUrl(_effectiveContent);
    final copied = await (() async {
      if (imageUrl != null) {
        final cleanText = MessageBubble.getCleanTextContent(content);
        await clipboardService.copyPlainText(
          cleanText.isNotEmpty
              ? cleanText
              : AppLocalizations.of(context)!.generatedImage,
        );
        return true;
      }
      if (widget.isUser) {
        await clipboardService.copyPlainText(content);
        return true;
      }
      return clipboardService.copyAsRichText(content);
    })();
    if (!copied) return;
    if (mounted) {
      setState(() => _copied = true);
      if (targetContext.mounted) {
        PixelFx.burstAt(context, target: targetContext, spec: PixelBurst.copy);
      }
      _copyRevert?.cancel();
      _copyRevert = Timer(AppMotionFx.copyRevert, () {
        if (mounted) setState(() => _copied = false);
      });
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.copiedToClipboard,
        placement: ToastPlacement.aboveComposer,
      );
    }
  }

  Future<void> _shareMessage(BuildContext buttonContext) async {
    HapticHelper.light();
    final content = _readableContent();

    // For image messages, share only the clean text
    final imageUrl = MessageBubble.extractImageUrl(_effectiveContent);
    final shareText = imageUrl != null
        ? MessageBubble.getCleanTextContent(content)
        : content;
    final payload = shareText.isNotEmpty ? shareText : content;
    final plain = markdownToPlainText(shareText);
    final copyText = plain.isNotEmpty
        ? plain
        : (imageUrl != null
              ? AppLocalizations.of(context)!.generatedImage
              : content);
    final render = buttonContext.findRenderObject();
    final origin = render is RenderBox && render.hasSize
        ? render.localToGlobal(Offset.zero) & render.size
        : Rect.fromCenter(
            center: MediaQuery.sizeOf(context).center(Offset.zero),
            width: 1,
            height: 1,
          );
    final choice = await showAppSheet<MessageShareChoice>(
      context: context,
      builder: (_) => const MessageShareSheet(),
    );
    if (!mounted || choice == null) return;

    try {
      if (choice == MessageShareChoice.systemShare) {
        await SharePlus.instance.share(
          ShareParams(text: payload, sharePositionOrigin: origin),
        );
        return;
      }

      await ref
          .read(chatClipboardControllerProvider)
          .copyPlainText(
            choice == MessageShareChoice.copyMarkdown ? content : copyText,
          );
      if (mounted) {
        AppFeedback.success(
          context,
          AppLocalizations.of(context)!.copiedToClipboard,
          placement: ToastPlacement.aboveComposer,
        );
      }
    } on PlatformException {
      if (mounted) {
        AppFeedback.error(context, AppLocalizations.of(context)!.unknownError);
      }
    }
  }

  void _reportMessage() {
    HapticHelper.light();
    showContactDeveloperSheet(
      context: context,
      message: widget.message,
      // An attachment-only reply has no text; its placeholder is never sent.
      contentOverride: widget.showContentActions ? _effectiveContent : '',
      initialReason: ContactReason.reportAiContent,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Inline TTS audio player
          if (_ttsFilePath != null)
            Container(
              margin: const EdgeInsets.only(bottom: 4),
              decoration: BoxDecoration(
                color: context.chroma.surface,
                borderRadius: AppRadius.rM,
                border: Border.all(color: context.chroma.borderSubtle),
              ),
              child: AudioMessagePlayer(
                key: ValueKey(_ttsFilePath),
                filePath: _ttsFilePath!,
                autoPlay: true,
              ),
            ),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              if (widget.showContentActions) ...[
                if (widget.isUser && widget.onEdit != null)
                  Interactive(
                    style: InteractiveStyle.action,
                    onTap: () {
                      HapticHelper.light();
                      widget.onEdit?.call();
                    },
                    semanticLabel: l10n.edit,
                    child: _actionVisual(
                      context,
                      const Icon(AppIcons.editOutlined, size: 14),
                      l10n.edit,
                    ),
                  ),
                if (!widget.isUser && widget.onRegenerate != null)
                  Interactive(
                    style: InteractiveStyle.action,
                    onTap: () {
                      HapticHelper.light();
                      widget.onRegenerate?.call();
                    },
                    semanticLabel: l10n.regenerate,
                    child: _actionVisual(
                      context,
                      const Icon(AppIcons.restore, size: 14),
                      l10n.regenerate,
                    ),
                  ),
                if (!widget.isUser)
                  Interactive(
                    style: InteractiveStyle.action,
                    onTap: _toggleSpeech,
                    semanticLabel: l10n.read,
                    child: _actionVisual(
                      context,
                      _isLoadingAudio
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: context.chroma.textTertiary,
                              ),
                            )
                          : _isDeviceTtsSpeaking
                          ? const ReadAloudEqualizer()
                          : Icon(
                              _ttsFilePath != null
                                  ? AppIcons.close
                                  : AppIcons.volumeUp,
                              size: 14,
                            ),
                      _isLoadingAudio
                          ? (_progressText.isNotEmpty
                                ? _progressText
                                : l10n.loading)
                          : _ttsFilePath != null
                          ? l10n.close
                          : _isDeviceTtsSpeaking
                          ? l10n.stop
                          : l10n.read,
                    ),
                  ),
                Builder(
                  builder: (buttonContext) => Interactive(
                    style: InteractiveStyle.action,
                    onTap: () => _copyToClipboard(buttonContext),
                    semanticLabel: _copied ? l10n.copiedToClipboard : l10n.copy,
                    child: _actionVisual(
                      context,
                      CopyMorphIcon(
                        copied: _copied,
                        size: 14,
                        color: _copied
                            ? context.chroma.success
                            : context.chroma.textTertiary,
                      ),
                      _copied ? l10n.copiedToClipboard : l10n.copy,
                    ),
                  ),
                ),
                Builder(
                  builder: (buttonContext) => Interactive(
                    style: InteractiveStyle.action,
                    onTap: () => _shareMessage(buttonContext),
                    semanticLabel: l10n.share,
                    child: _actionVisual(
                      context,
                      const Icon(AppIcons.share, size: 14),
                      l10n.share,
                    ),
                  ),
                ),
              ],
              if (!widget.isUser &&
                  (widget.showContentActions || widget.showReport))
                Interactive(
                  style: InteractiveStyle.action,
                  onTap: _reportMessage,
                  semanticLabel: l10n.report,
                  child: _actionVisual(
                    context,
                    const Icon(AppIcons.flagOutlined, size: 14),
                    l10n.report,
                  ),
                ),
              if (widget.showContentActions)
                Interactive(
                  style: InteractiveStyle.action,
                  onTap: () => widget.isUser
                      ? _showUserMessageInfo(context)
                      : _showResponseInfo(context),
                  semanticLabel: l10n.info,
                  child: _actionVisual(
                    context,
                    const Icon(AppIcons.infoOutline, size: 14),
                    l10n.info,
                  ),
                ),
              if (PlatformUI.isMobile && widget.onDelete != null)
                Interactive(
                  style: InteractiveStyle.action,
                  onTap: widget.onDelete,
                  semanticLabel: l10n.delete,
                  child: _actionVisual(
                    context,
                    const Icon(AppIcons.deleteOutline, size: 14),
                    l10n.delete,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _actionVisual(BuildContext context, Widget icon, String label) {
    final showLabel = AppLayoutClass.of(context) != AppLayoutClass.phone;
    final content = SizedBox(
      width: showLabel ? null : 28,
      height: PlatformUI.isDesktop ? 20 : 32,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          if (showLabel) ...[
            const SizedBox(width: 6),
            Text(label, style: AppTypography.compactLabel),
          ],
        ],
      ),
    );
    return showLabel ? content : Tooltip(message: label, child: content);
  }

  void _showResponseInfo(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final message = widget.message;
    final isAgent = isAgentMessageRequestMetadata(message.requestMetadata);
    final receipt = isAgent
        ? AgentMessageCostReceipt.fromMetadata(message.requestMetadata)
        : null;
    final approximate = isAgent && (receipt == null || receipt.isApproximate);
    final displayedCost = isAgent && receipt != null
        ? receipt.displayedCost
        : message.cost;
    final costLabel = displayedCost != null && (isAgent || displayedCost > 0)
        ? '${approximate ? '≈ ' : ''}\$${displayedCost.toStringAsFixed(6)}'
        : receipt != null && receipt.held.isNotEmpty
        ? l10n.budgetPendingUnpriced
        : l10n.notAvailable;
    final costRow = _buildInfoRow(context, l10n.responseCost, costLabel);

    showAppDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Icon(
              AppIcons.infoOutline,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Text(l10n.responseInfo),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildInfoRow(
              context,
              l10n.model,
              message.modelId != null
                  ? _formatModelName(message.modelId!)
                  : l10n.notAvailable,
            ),
            const Divider(),
            if (approximate)
              Tooltip(
                message: l10n.agentLegacyCostApproximate,
                child: Semantics(
                  label:
                      '${l10n.responseCost}: $costLabel. ${l10n.agentLegacyCostApproximate}',
                  child: ExcludeSemantics(child: costRow),
                ),
              )
            else
              costRow,
            const Divider(),
            _buildInfoRow(
              context,
              l10n.promptTokens,
              message.promptTokens?.toString() ?? l10n.notAvailable,
            ),
            _buildInfoRow(
              context,
              l10n.completionTokens,
              message.completionTokens?.toString() ?? l10n.notAvailable,
            ),
            _buildInfoRow(context, l10n.totalTokens, _getTotalTokens(message)),
            const Divider(),
            _buildInfoRow(
              context,
              l10n.thinkingUsed,
              message.thinkingContent != null &&
                      message.thinkingContent!.isNotEmpty
                  ? l10n.yes
                  : l10n.no,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.close),
          ),
        ],
      ),
    );
  }

  /// Show info dialog for user messages with request metadata
  void _showUserMessageInfo(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final message = widget.message;
    final colorScheme = Theme.of(context).colorScheme;

    // Parse request metadata if available
    Map<String, dynamic>? metadata;
    if (message.requestMetadata != null &&
        message.requestMetadata!.isNotEmpty) {
      try {
        metadata = jsonDecode(message.requestMetadata!) as Map<String, dynamic>;
      } catch (e) {
        // Invalid JSON - will show N/A in dialog
        AppLogger.instance.event(
          LogEvents.chatMessageMetadataParseDegraded,
          fields: {'errorRuntimeType': LogValue.errorType(e)},
          error: e,
          localErrorDetail: true,
        );
      }
    }

    showAppDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            Icon(AppIcons.infoOutline, color: colorScheme.primary),
            const SizedBox(width: 8),
            Text(l10n.userMessageInfo),
          ],
        ),
        content: metadata != null
            ? SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Message Content Sent
                    _buildExpandableTextSection(
                      context,
                      l10n.messageSent,
                      message.content,
                      colorScheme,
                    ),
                    const Divider(),
                    // Model
                    _buildInfoRow(
                      context,
                      l10n.model,
                      metadata['modelId'] != null
                          ? _formatModelName(metadata['modelId'] as String)
                          : l10n.notAvailable,
                    ),
                    const Divider(),
                    // Model Settings
                    if (metadata['modelSettings'] != null) ...[
                      _buildModelSettingsSection(
                        context,
                        metadata['modelSettings'] as Map<String, dynamic>,
                        l10n,
                      ),
                      const Divider(),
                    ],
                    // Web Search
                    _buildInfoRow(
                      context,
                      l10n.webSearch,
                      metadata['webSearch'] != null
                          ? l10n.enabled
                          : l10n.disabled,
                    ),
                    if (metadata['webSearch'] != null) ...[
                      Padding(
                        padding: const EdgeInsets.only(left: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildInfoRow(
                              context,
                              l10n.searchDepth,
                              (metadata['webSearch']
                                          as Map<
                                            String,
                                            dynamic
                                          >)['searchContextSize']
                                      ?.toString()
                                      .toUpperCase() ??
                                  l10n.notAvailable,
                            ),
                          ],
                        ),
                      ),
                    ],
                    const Divider(),
                    // ZDR Mode
                    _buildInfoRow(
                      context,
                      l10n.zeroDataRetention,
                      metadata['zdrEnabled'] == true
                          ? l10n.enabled
                          : l10n.disabled,
                    ),
                    const Divider(),
                    // Attachments
                    if (metadata['attachments'] != null) ...[
                      _buildAttachmentsSection(
                        context,
                        metadata['attachments'] as Map<String, dynamic>,
                        l10n,
                      ),
                      const Divider(),
                    ],
                    // System Prompt
                    _buildSystemPromptSection(
                      context,
                      _systemPromptDisplayText(metadata['systemPrompt'], l10n),
                      l10n,
                      colorScheme,
                    ),
                  ],
                ),
              )
            : Text(
                l10n.notAvailable,
                style: TextStyle(
                  color: colorScheme.onSurfaceVariant,
                  fontStyle: FontStyle.italic,
                ),
              ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.close),
          ),
        ],
      ),
    );
  }

  Widget _buildModelSettingsSection(
    BuildContext context,
    Map<String, dynamic> settings,
    AppLocalizations l10n,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.modelSettings,
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        _buildInfoRow(
          context,
          l10n.temperature,
          settings['temperature']?.toString() ?? l10n.notAvailable,
        ),
        if (settings['maxTokens'] != null)
          _buildInfoRow(
            context,
            l10n.maxTokens,
            settings['maxTokens'].toString(),
          ),
        if (settings['reasoningEffort'] != null)
          _buildInfoRow(
            context,
            l10n.thinkingEffort,
            settings['reasoningEffort'].toString().toUpperCase(),
          ),
      ],
    );
  }

  Widget _buildAttachmentsSection(
    BuildContext context,
    Map<String, dynamic> attachments,
    AppLocalizations l10n,
  ) {
    final images = attachments['images'] as int? ?? 0;
    final documents = attachments['documents'] as int? ?? 0;
    final audio = attachments['audio'] as int? ?? 0;
    final total = images + documents + audio;

    if (total == 0) {
      return _buildInfoRow(context, l10n.attachmentsSent, l10n.none);
    }

    final parts = <String>[];
    if (images > 0) parts.add('$images image${images > 1 ? 's' : ''}');
    if (documents > 0) parts.add('$documents doc${documents > 1 ? 's' : ''}');
    if (audio > 0) parts.add('$audio audio');

    return _buildInfoRow(context, l10n.attachmentsSent, parts.join(', '));
  }

  Widget _buildSystemPromptSection(
    BuildContext context,
    String? systemPrompt,
    AppLocalizations l10n,
    ColorScheme colorScheme,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.systemPrompt,
          style: Theme.of(
            context,
          ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          constraints: const BoxConstraints(maxHeight: 150),
          child: SingleChildScrollView(
            child: Text(
              systemPrompt ?? l10n.none,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: systemPrompt != null
                    ? colorScheme.onSurfaceVariant
                    : colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                fontStyle: systemPrompt != null ? null : FontStyle.italic,
              ),
            ),
          ),
        ),
      ],
    );
  }

  String? _systemPromptDisplayText(
    Object? systemPromptMetadata,
    AppLocalizations l10n,
  ) {
    if (systemPromptMetadata is Map) {
      final configured =
          systemPromptMetadata['configured'] == true ||
          (systemPromptMetadata['byteCount'] is num &&
              (systemPromptMetadata['byteCount'] as num) > 0);
      return configured ? l10n.configured : null;
    }
    if (systemPromptMetadata is String &&
        systemPromptMetadata.trim().isNotEmpty) {
      return l10n.configured;
    }
    return null;
  }

  /// Builds an expandable/scrollable text section for long content
  Widget _buildExpandableTextSection(
    BuildContext context,
    String title,
    String content,
    ColorScheme colorScheme,
  ) {
    final isLong = content.length > 200;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              title,
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
            ),
            if (isLong) ...[
              const SizedBox(width: 8),
              Text(
                '(${content.length} chars)',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(8),
          ),
          constraints: const BoxConstraints(maxHeight: 120),
          child: SingleChildScrollView(
            child: SelectableText(
              content,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInfoRow(BuildContext context, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  String _getTotalTokens(Message message) {
    if (message.promptTokens != null && message.completionTokens != null) {
      return (message.promptTokens! + message.completionTokens!).toString();
    }
    if (message.tokenCount != null) {
      return message.tokenCount.toString();
    }
    return AppLocalizations.of(context)!.notAvailable;
  }
}

/// Format model ID into a readable name (shared utility).
String _formatModelName(String modelId) {
  // Remove provider prefix if present (e.g., "openai/" or "google/")
  String name = modelId;
  if (modelId.contains('/')) {
    name = modelId.split('/').last;
  }

  // Remove version suffixes like ":free" or "-20241220"
  if (name.contains(':')) {
    name = name.split(':').first;
  }

  // Clean up common patterns
  name = name
      .replaceAll('-exp', '')
      .replaceAll('-preview', ' Preview')
      .replaceAll('-latest', '');

  // Capitalize first letter of each segment
  return name
      .split('-')
      .map(
        (part) => part.isNotEmpty
            ? '${part[0].toUpperCase()}${part.substring(1)}'
            : '',
      )
      .join(' ')
      .trim();
}

/// Plain-text variant used where Markdown syntax would be shown literally,
/// such as search-highlighted message text.
String readablePlainUiAnswer(BuildContext context, String text) =>
    readableUiAnswer(context, text, style: UiPlainTextStyle.plain);

/// Converts answer visuals using the labels of the current presentation locale.
String readableUiAnswer(
  BuildContext context,
  String text, {
  UiPlainTextStyle style = UiPlainTextStyle.markdown,
  bool isStreaming = false,
}) {
  final l10n = AppLocalizations.of(context)!;
  return uiBlocksToPlainText(
    text,
    style: style,
    prosLabel: l10n.uiBlockPros,
    consLabel: l10n.uiBlockCons,
    isStreaming: isStreaming,
  );
}

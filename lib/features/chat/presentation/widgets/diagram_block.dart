// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:path/path.dart' as p;
import '../../../settings/presentation/widgets/download_location_controls.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/utils/app_directories.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import 'bubbles/code_bubble.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../data/providers/chat_diagram_render_provider.dart';
import '../../data/providers/chat_utility_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';

enum DiagramType { mermaid, svg }

class DiagramBlockWidget extends ConsumerStatefulWidget {
  final String code;
  final DiagramType type;
  final ColorScheme colorScheme;

  const DiagramBlockWidget({
    super.key,
    required this.code,
    required this.type,
    required this.colorScheme,
  });

  @override
  ConsumerState<DiagramBlockWidget> createState() => _DiagramBlockWidgetState();
}

class _DiagramBlockWidgetState extends ConsumerState<DiagramBlockWidget> {
  /// Processed SVG ready for flutter_svg rendering.
  String? _processedSvg;

  bool _hasError = false;
  bool _loading = false;
  bool _showSource = false;
  bool _expanded = false;
  bool _svgRenderFailurePending = false;
  int _renderRevision = 0;

  static const double _collapsedMaxHeight = 400;

  @override
  void initState() {
    super.initState();
    _render();
  }

  @override
  void didUpdateWidget(DiagramBlockWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.code != widget.code ||
        oldWidget.type != widget.type ||
        oldWidget.colorScheme.brightness != widget.colorScheme.brightness) {
      _render();
    }
  }

  Future<void> _render() async {
    final revision = ++_renderRevision;
    _svgRenderFailurePending = false;
    final cs = widget.colorScheme;
    final colors = ChatDiagramColors(
      nodeFill: cs.surfaceContainerHighest,
      nodeStroke: cs.outline,
      textColor: cs.onSurface,
      edgeColor: cs.onSurfaceVariant,
      bgColor: cs.surface,
    );
    final renderer = ref.read(chatDiagramRenderControllerProvider);

    if (widget.type == DiagramType.svg) {
      // Inline SVG — process directly, no network call
      try {
        final processed = renderer.processSvg(widget.code, colors: colors);
        setState(() {
          _processedSvg = processed;
          _loading = false;
          _hasError = false;
        });
      } on ChatDiagramRenderException catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.chatDiagramInlineProcessFailed,
          fields: {
            'reason': LogValue.name(error.type),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
          error: error,
          stackTrace: stackTrace,
        );
        setState(() {
          _processedSvg = null;
          _loading = false;
          _hasError = true;
        });
      }
      return;
    }

    // Local cache inspection never grants permission to disclose the source.
    final clock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiDiagramRenderTrace,
      fields: {
        'phase': LogValue.token('started'),
        'revision': LogValue.count(revision),
      },
      releaseVisible: true,
    );
    setState(() {
      _processedSvg = null;
      _loading = false;
      _hasError = false;
      _showSource = false;
    });

    try {
      final isDark = cs.brightness == Brightness.dark;
      final code = widget.code;
      final cached = await bounded(
        renderer.cachedMermaid(code, isDark: isDark, colors: colors),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.chatDiagramUnexpectedRenderFailed,
        fields: {'revision': LogValue.count(revision)},
      );
      if (!mounted || revision != _renderRevision) return;
      if (cached == null && !renderer.hasConsent(code)) {
        AppLogger.instance.event(
          LogEvents.uiDiagramRenderTrace,
          fields: {
            'phase': LogValue.token('awaiting_consent'),
            'revision': LogValue.count(revision),
            'duration': LogValue.elapsed(clock.elapsed),
          },
          releaseVisible: true,
        );
        return;
      }
      if (cached == null) setState(() => _loading = true);
      final processed =
          cached ??
          await bounded(
            renderer.renderMermaid(code, isDark: isDark, colors: colors),
            within: InteractionBudgets.network,
            onTimeout: LogEvents.chatDiagramUnexpectedRenderFailed,
            fields: {'revision': LogValue.count(revision)},
          );

      AppLogger.instance.event(
        LogEvents.uiDiagramRenderTrace,
        fields: {
          'phase': LogValue.token('ok'),
          'cached': LogValue.flag(cached != null),
          'revision': LogValue.count(revision),
          'duration': LogValue.elapsed(clock.elapsed),
        },
        releaseVisible: true,
      );
      if (mounted && revision == _renderRevision) {
        setState(() {
          _processedSvg = processed;
          _loading = false;
        });
      }
    } on ChatDiagramRenderException catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatDiagramMermaidRenderFailed,
        fields: {
          'reason': LogValue.name(error.type),
          'errorRuntimeType': LogValue.errorType(error),
          'duration': LogValue.elapsed(clock.elapsed),
          'errorCode': LogValue.errorCode(error.errorCode),
          'revision': LogValue.count(revision),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && revision == _renderRevision) {
        setState(() {
          _processedSvg = null;
          _hasError = true;
          _loading = false;
        });
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.performanceBoundedOperationTimedOut
            : LogEvents.chatDiagramUnexpectedRenderFailed,
        fields: {
          'revision': LogValue.count(revision),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.operationTimedOut
                : AppErrorCode.asyncReadFailed,
          ),
          'duration': LogValue.elapsed(clock.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted && revision == _renderRevision) {
        setState(() {
          _processedSvg = null;
          _hasError = true;
          _loading = false;
        });
      }
    }
  }

  Future<void> _copySource() async {
    final copied = await runGuardedAction<bool>(
      context,
      event: LogEvents.chatDiagramCopyFailed,
      within: InteractionBudgets.provider,
      failureMessage: (l10n) => l10n.unknownError,
      action: () async {
        await Clipboard.setData(
          ClipboardData(text: widget.code),
        ).timeout(InteractionBudgets.provider);
        return true;
      },
    );
    if (copied != true || !mounted) return;

    final l10n = AppLocalizations.of(context)!;
    AppFeedback.success(
      context,
      l10n.diagramCopiedSource,
      placement: ToastPlacement.aboveComposer,
    );
  }

  Future<void> _export() async {
    if (_processedSvg == null) return;

    Directory? staging;
    try {
      final tempDir = await AppDirectories.getCacheDirectory(
        identity: ref.read(localDataIdentityProvider),
      ).timeout(InteractionBudgets.storage);
      staging = await tempDir.createTemp('diagram-');
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final fileName = 'diagram_$timestamp.svg';
      final tempPath = p.join(staging.path, fileName);
      // Join this local write before cleanup can retire the staging file.
      await File(tempPath).writeAsString(_processedSvg!);

      final saver = ref.read(chatFileSaveControllerProvider);
      final savedPath = await saver.saveFile(tempPath, customName: fileName);

      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.success(
          context,
          l10n.diagramExported(savedPath),
          placement: ToastPlacement.aboveComposer,
        );
      }
    } catch (error) {
      if (error is DownloadCancelled) return;
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.chatDiagramExportTimedOut
            : _isFileSaveOutcomeUnknown(error)
            ? LogEvents.chatDiagramExportDegraded
            : LogEvents.chatDiagramExportFailed,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
        localErrorDetail: true,
      );
      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        if (showDownloadLocationError(context, ref, error)) return;
        if (error is TimeoutException || _isFileSaveOutcomeUnknown(error)) {
          AppFeedback.warning(
            context,
            l10n.fileSaveUnconfirmed,
            placement: ToastPlacement.aboveComposer,
          );
        } else {
          AppFeedback.error(context, l10n.diagramError);
        }
      }
    } finally {
      if (staging != null) {
        try {
          if (await staging.exists()) await staging.delete(recursive: true);
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.storageTemporaryFileCleanupDegraded,
            fields: {
              'entityKind': LogValue.token('diagram_export'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.fileSaveStagingOutcomeUnknown,
              ),
            },
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = widget.colorScheme;
    final l10n = AppLocalizations.of(context)!;

    final needsConsent =
        widget.type == DiagramType.mermaid &&
        !_loading &&
        _processedSvg == null;
    if (needsConsent && !_hasError) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          CodeBubble(language: 'mermaid', code: widget.code),
          _buildConsent(l10n),
        ],
      );
    }

    return Container(
      width: double.infinity,
      clipBehavior: Clip.hardEdge,
      decoration: BoxDecoration(
        color: cs.brightness == Brightness.dark
            ? cs.surface
            : cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        border: cs.brightness == Brightness.dark
            ? Border.all(color: cs.outline.withValues(alpha: 0.3))
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildToolbar(l10n, cs),
          if (_showSource)
            _buildSourceView(cs)
          else if (_loading)
            _buildLoading(cs)
          else if (_hasError)
            _buildError(l10n, cs)
          else if (_processedSvg != null)
            _buildRendered(cs),
          if (needsConsent) _buildConsent(l10n),
        ],
      ),
    );
  }

  void _consentAndRender() {
    if (_loading) return;
    ref.read(chatDiagramRenderControllerProvider).grantConsent(widget.code);
    _render();
  }

  Widget _buildConsent(AppLocalizations l10n) {
    final action = l10n.diagramRenderAction;
    final disclosure = l10n.diagramRenderDisclosure('mermaid.ink');
    return Semantics(
      button: true,
      label: '$action: $disclosure',
      excludeSemantics: true,
      onTap: _consentAndRender,
      child: Material(
        color: context.chroma.surfaceRaised,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rM,
          side: BorderSide(color: context.chroma.borderSubtle),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _consentAndRender,
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Row(
              children: [
                Icon(
                  Icons.image_outlined,
                  size: 32,
                  color: context.chroma.textTertiary,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        action,
                        style: AppTypography.compactLabel.copyWith(
                          color: context.chroma.accentInk,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.s),
                      Text(
                        disclosure,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildToolbar(AppLocalizations l10n, ColorScheme cs) {
    final label = widget.type == DiagramType.mermaid ? 'Mermaid' : 'SVG';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: cs.outline.withValues(alpha: 0.2)),
        ),
      ),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: cs.onSurfaceVariant,
            ),
          ),
          const Spacer(),
          // Toggle source/rendered
          _toolbarButton(
            icon: _showSource ? Icons.image_outlined : Icons.code,
            tooltip: _showSource
                ? l10n.diagramViewRendered
                : l10n.diagramViewSource,
            onPressed: () => setState(() => _showSource = !_showSource),
            cs: cs,
          ),
          // Copy source
          _toolbarButton(
            icon: Icons.copy,
            tooltip: l10n.copy,
            onPressed: _copySource,
            cs: cs,
          ),
          // Export
          if (_processedSvg != null)
            _toolbarButton(
              icon: Icons.save_alt,
              tooltip: l10n.diagramExport,
              onPressed: _export,
              cs: cs,
            ),
        ],
      ),
    );
  }

  Widget _toolbarButton({
    required IconData icon,
    required String tooltip,
    required VoidCallback onPressed,
    required ColorScheme cs,
  }) {
    return Semantics(
      label: tooltip,
      button: true,
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: onPressed,
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Icon(icon, size: 16, color: cs.onSurfaceVariant),
          ),
        ),
      ),
    );
  }

  Widget _buildSourceView(ColorScheme cs) {
    final displayCode = Utf16Sanitizer.prepareForTextLayout(widget.code);

    return Padding(
      padding: const EdgeInsets.all(12),
      child: SelectableText(
        displayCode,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 13,
          color: cs.brightness == Brightness.dark ? cs.tertiary : cs.primary,
        ),
      ),
    );
  }

  Widget _buildLoading(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
        ),
      ),
    );
  }

  Widget _buildError(AppLocalizations l10n, ColorScheme cs) {
    final displayCode = Utf16Sanitizer.prepareForTextLayout(widget.code);

    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.error_outline, size: 16, color: cs.error),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  l10n.diagramError,
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ),
              TextButton.icon(
                onPressed: _render,
                icon: const Icon(Icons.refresh, size: 14),
                label: Text(l10n.retry, style: const TextStyle(fontSize: 12)),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          // Show raw code as fallback
          SelectableText(
            displayCode,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              color: cs.brightness == Brightness.dark
                  ? cs.tertiary
                  : cs.primary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRendered(ColorScheme cs) {
    final revision = _renderRevision;
    final svgWidget = SvgPicture.string(
      _processedSvg!,
      fit: BoxFit.contain,
      placeholderBuilder: (_) => _buildLoading(cs),
      errorBuilder: (context, error, stackTrace) {
        if (revision != _renderRevision) return const SizedBox.shrink();
        _handleSvgRenderFailure(error, stackTrace, revision);
        return _buildError(AppLocalizations.of(context)!, cs);
      },
    );

    final content = Padding(
      padding: const EdgeInsets.all(8),
      child: _expanded
          ? InteractiveViewer(minScale: 0.5, maxScale: 4.0, child: svgWidget)
          : ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: _collapsedMaxHeight),
              child: svgWidget,
            ),
    );

    return GestureDetector(
      onTap: () => setState(() => _expanded = !_expanded),
      child: content,
    );
  }

  void _handleSvgRenderFailure(
    Object error,
    StackTrace? stackTrace,
    int revision,
  ) {
    if (revision != _renderRevision || _svgRenderFailurePending || _hasError) {
      return;
    }
    _svgRenderFailurePending = true;
    AppLogger.instance.event(
      LogEvents.chatDiagramSvgDisplayFailed,
      fields: {
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.imageRenderFailed),
        'revision': LogValue.count(revision),
      },
      error: error,
      stackTrace: stackTrace ?? StackTrace.current,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A new render owns both the pending flag and any visible error state.
      if (!mounted || revision != _renderRevision) return;
      _svgRenderFailurePending = false;
      if (_hasError) return;
      setState(() {
        _processedSvg = null;
        _hasError = true;
      });
    });
  }
}

bool _isFileSaveOutcomeUnknown(Object error) {
  if (error is! LoggableError) return false;
  return switch (error.errorCode) {
    AppErrorCode.fileSaveDestinationOutcomeUnknown ||
    AppErrorCode.fileSaveStagingOutcomeUnknown ||
    AppErrorCode.fileSaveGalleryOutcomeUnknown => true,
    _ => false,
  };
}

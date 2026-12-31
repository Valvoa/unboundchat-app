// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/app_overlays.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../chat/presentation/desktop/sidebar_toggle.dart';
import '../application/desktop_viewer_providers.dart';
import '../domain/desktop_viewer.dart';
import 'desktop_web_view.dart';

/// Sensitive remote desktop surface; Watch is the only initial mode.
class DesktopViewerScreen extends ConsumerWidget {
  const DesktopViewerScreen({required this.target, super.key});
  final DesktopHelpTarget target;
  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      DesktopViewerPane(viewer: ref.watch(desktopViewerProvider(target)));
}

/// Testable view. A missing integration or capture guard never renders pixels.
class DesktopViewerPane extends StatefulWidget {
  const DesktopViewerPane({
    required this.viewer,
    this.surfaceBuilder,
    super.key,
  });
  final DesktopViewer? viewer;
  final Widget Function(BuildContext, DesktopViewer)? surfaceBuilder;
  @override
  State<DesktopViewerPane> createState() => _DesktopViewerPaneState();
}

class _DesktopViewerPaneState extends State<DesktopViewerPane>
    with WidgetsBindingObserver {
  bool _confirmationOpen = false;
  Object? _keyboardGeneration;
  GlobalKey<DesktopWebViewState>? _webViewKey;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.viewer?.addListener(_changed);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(widget.viewer?.open());
    });
  }

  @override
  void didUpdateWidget(DesktopViewerPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewer != widget.viewer) {
      oldWidget.viewer?.removeListener(_changed);
      oldWidget.viewer?.close();
      widget.viewer?.addListener(_changed);
      final next = widget.viewer;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(widget.viewer, next)) unawaited(next?.open());
      });
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Native biometric UI owns focus while pixels and input are already retired.
    // A real pause/hidden event still cancels the pending approval.
    if (state == AppLifecycleState.inactive &&
        widget.viewer?.biometricPromptActive == true) {
      return;
    }
    if (state != AppLifecycleState.resumed) {
      widget.viewer?.suspend(locked: false);
    }
  }

  @override
  void dispose() {
    widget.viewer?.removeListener(_changed);
    widget.viewer?.close();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _confirm() async {
    if (_confirmationOpen) return;
    _confirmationOpen = true;
    final viewer = widget.viewer!;
    final generation = viewer.surfaceGeneration;
    final l = AppLocalizations.of(context)!;
    try {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (context) => Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height,
          ),
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l.desktopTakeoverTakeOver,
                  style: AppTypography.screenTitle,
                ),
                const SizedBox(height: AppSpacing.l),
                Text(l.desktopTakeoverConfirm),
                const SizedBox(height: AppSpacing.xl),
                Wrap(
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.s,
                  children: [
                    CtaButton(
                      label: l.cancel,
                      variant: CtaVariant.secondary,
                      onPressed: () => Navigator.pop(context, false),
                    ),
                    CtaButton(
                      label: l.desktopTakeoverTakeOver,
                      onPressed: () => Navigator.pop(context, true),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      if (mounted &&
          identical(widget.viewer, viewer) &&
          identical(generation, viewer.surfaceGeneration)) {
        await viewer.takeOver(confirmed: confirmed == true);
      }
      // log-hygiene: ignore renderFailed emits agent.desktop_operation.failed/timed_out.
    } catch (error) {
      viewer.renderFailed(error);
    } finally {
      _confirmationOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final viewer = widget.viewer, state = widget.viewer?.state;
    final expandSidebar = SidebarExpandScope.of(context);
    final keepBackButton =
        expandSidebar != null &&
        ModalRoute.of(context)?.impliesAppBarDismissal == true;
    final live =
        state == DesktopViewerState.watch ||
        state == DesktopViewerState.control;
    if (viewer != null &&
        !identical(_keyboardGeneration, viewer.surfaceGeneration)) {
      _keyboardGeneration = viewer.surfaceGeneration;
      _webViewKey = GlobalKey<DesktopWebViewState>();
    }
    final busy = [
      DesktopViewerState.connecting,
      DesktopViewerState.approving,
      DesktopViewerState.releasing,
    ].contains(state);
    final label = switch (state) {
      DesktopViewerState.watch => l.desktopTakeoverWatch,
      DesktopViewerState.control => l.desktopTakeoverControl,
      DesktopViewerState.locked => l.desktopTakeoverLocked,
      DesktopViewerState.paused => l.desktopTakeoverPaused,
      DesktopViewerState.unknown => l.desktopTakeoverUnknown,
      DesktopViewerState.connecting => l.desktopTakeoverConnecting,
      DesktopViewerState.approving => l.desktopTakeoverApproving,
      DesktopViewerState.releasing => l.desktopTakeoverReleasing,
      _ => l.desktopTakeoverUnavailable,
    };
    return Scaffold(
      backgroundColor: context.chroma.canvas,
      appBar: AppBar(
        title: Text(l.desktopTakeoverTitle),
        leadingWidth: keepBackButton ? AppLayout.hitTarget * 2 : null,
        leading: expandSidebar == null
            ? null
            : keepBackButton
            ? Row(
                children: [
                  expandSidebar,
                  const SizedBox.square(
                    dimension: AppLayout.hitTarget,
                    child: BackButton(),
                  ),
                ],
              )
            : Center(child: expandSidebar),
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => Column(
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: constraints.maxHeight / 2,
                ),
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            label,
                            style: AppTypography.screenTitle.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s),
                        Text(
                          l.desktopTakeoverPrivacy,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.textSecondary,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.m),
                        Wrap(
                          spacing: AppSpacing.s,
                          runSpacing: AppSpacing.s,
                          children: [
                            if (state == DesktopViewerState.watch)
                              CtaButton(
                                label: l.desktopTakeoverTakeOver,
                                onPressedAsync: _confirm,
                              ),
                            if (state == DesktopViewerState.control)
                              CtaButton(
                                label: l.desktopTakeoverKeyboard,
                                variant: CtaVariant.secondary,
                                onPressedAsync: () async {
                                  final native = _webViewKey?.currentState;
                                  if (native == null) {
                                    viewer!.renderFailed(
                                      StateError('desktop_renderer_retired'),
                                    );
                                    return;
                                  }
                                  await native.showKeyboard();
                                },
                              ),
                            if (viewer?.canHandBack == true)
                              CtaButton(
                                label: l.desktopTakeoverHandBack,
                                variant: CtaVariant.secondary,
                                onPressedAsync: viewer!.handBack,
                              ),
                            if (!live &&
                                !busy &&
                                viewer != null &&
                                state != DesktopViewerState.locked)
                              CtaButton(
                                label: l.retry,
                                onPressedAsync: viewer.open,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(
                child: live
                    ? Semantics(
                        label: l.desktopTakeoverTitle,
                        child: KeyedSubtree(
                          key: ValueKey(viewer!.surfaceGeneration),
                          child:
                              widget.surfaceBuilder?.call(context, viewer) ??
                              DesktopWebView(
                                key: _webViewKey,
                                viewer: viewer,
                                control: state == DesktopViewerState.control,
                              ),
                        ),
                      )
                    : const SizedBox.expand(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/widgets/desktop_page_constraint.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/open_rail/pixel_field.dart';

/// Semantic frame shared by settings and Assistant hub destinations.
///
/// The canvas owns the restrained brand atmosphere, while the opaque chrome
/// and constrained content keep hierarchy consistent across phone and desktop.
class SettingsScaffold extends StatelessWidget {
  final String title;
  final List<Widget>? actions;
  final Widget? leading;
  final double? leadingWidth;
  final Widget child;

  /// Instructional titles retain the shared back lane and grow the header
  /// rather than hiding words at narrow widths or larger text sizes.
  final bool wrapTitle;

  /// Paint the ambient field on full pages. Popup routes use a flat canvas.
  final bool ambient;

  const SettingsScaffold({
    super.key,
    required this.title,
    required this.child,
    this.actions,
    this.leading,
    this.leadingWidth,
    this.ambient = true,
    this.wrapTitle = false,
  });

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final desktop = PlatformUI.isDesktop;
    final titleStyle =
        (desktop ? AppTypography.screenTitleDesktop : AppTypography.screenTitle)
            .copyWith(color: chroma.textPrimary);
    var toolbarHeight = desktop ? 52.0 : 56.0;
    if (wrapTitle) {
      final hasLeading = leading != null || Navigator.of(context).canPop();
      final available =
          MediaQuery.sizeOf(context).width -
          (hasLeading ? 56 : 0) -
          AppSpacing.l * 2 -
          (actions?.length ?? 0) * AppLayout.hitTarget;
      final painter = TextPainter(
        text: TextSpan(text: title, style: titleStyle),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout(maxWidth: math.max(1, available));
      toolbarHeight = math.max(toolbarHeight, painter.height + AppSpacing.l);
      painter.dispose();
    }
    final showAmbient = ambient && ModalRoute.of(context) is! PopupRoute;
    final scaffold = Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        centerTitle: false,
        toolbarHeight: toolbarHeight,
        backgroundColor: chroma.chrome.withValues(
          alpha: AppAtmosphere.headerTintOpacity,
        ),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        iconTheme: IconThemeData(color: chroma.textPrimary),
        leading: leading,
        leadingWidth: leadingWidth,
        title: Text(
          title,
          semanticsLabel: title,
          maxLines: wrapTitle ? 4 : 1,
          softWrap: wrapTitle,
          style: titleStyle,
        ),
        actions: actions,
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(height: 1, color: chroma.borderSubtle),
        ),
      ),
      body: SafeArea(
        top: false,
        child: DesktopPageConstraint(
          maxWidth: AppLayout.contentMax,
          child: Builder(
            builder: (context) {
              final mq = MediaQuery.of(context);
              return MediaQuery(
                data: mq.copyWith(
                  padding: mq.padding.copyWith(
                    top: mq.padding.top + 8,
                    bottom: mq.padding.bottom + 40,
                  ),
                ),
                child: child,
              );
            },
          ),
        ),
      ),
    );
    return AppCanvas(
      tone: showAmbient ? AppCanvasTone.atmospheric : AppCanvasTone.plain,
      child: showAmbient ? PixelField(child: scaffold) : scaffold,
    );
  }
}

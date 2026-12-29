// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../shared/widgets/open_rail/pixel_field.dart';
import '../providers/chat_providers.dart';
import 'chat_app_bar.dart';
import 'animated_greeting.dart';

/// Empty-state view for the chat screen.
///
/// Two layouts, gated by `hasModel`:
///
/// 1. **No model selected** — a bounded brand introduction and a direct
///    model-picker action explain how to start.
/// 2. **Model selected, no messages yet** — editorial serif greeting
///    ("Good morning, *Alex*"), subtitle, and a 2×2 grid of
///    [_SuggestionCard]s that prefill the composer when tapped via
///    [suggestionPrefillProvider].
///
/// The suggestion grid hides automatically when the soft keyboard is
/// open to keep the cards clear of the composer while typing.
class ChatEmptyState extends ConsumerWidget {
  const ChatEmptyState({
    super.key,
    required this.hasModel,
    this.composerHeight = 0,
  });

  final bool hasModel;

  /// Height of the floating composer, when hosted by the chat screen.
  final double composerHeight;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    if (!hasModel) {
      return Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.xxl,
            AppSpacing.xxl,
            AppSpacing.xxl,
            AppSpacing.xxl + composerHeight,
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: AppLayout.emptyChatMax),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // One introduction, then a quiet mark. Guidance never depends
                // on an arrow finding a header control in another layout.
                const AnimatedUbLogo(
                  dimension: 72,
                  intro: true,
                  introOnceKey: 'chat-model-setup',
                ),
                const SizedBox(height: AppSpacing.xl),
                Semantics(
                  header: true,
                  child: Text(
                    l10n.selectModel,
                    style: AppTypography.displaySerif.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                Text(
                  l10n.selectModelToStart,
                  style: AppTypography.chatBody.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: AppSpacing.xl),
                Interactive(
                  key: const ValueKey('chat-model-setup-action'),
                  style: InteractiveStyle.cta,
                  onTap: () => openChatEnginePicker(context, ref),
                  semanticLabel: l10n.chooseModel,
                  child: ExcludeSemantics(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          AppIcons.cpu,
                          size: 18,
                          color: context.chroma.onAccent,
                        ),
                        const SizedBox(width: AppSpacing.s),
                        Flexible(
                          child: Text(
                            l10n.chooseModel,
                            textAlign: TextAlign.center,
                            style: AppTypography.controlLabel.copyWith(
                              color: context.chroma.onAccent,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final period = ref.watch(chatGreetingPeriodProvider);
    final greeting = switch (period) {
      ChatGreetingPeriod.night => l10n.greetingNight,
      ChatGreetingPeriod.morning => l10n.greetingMorning,
      ChatGreetingPeriod.afternoon => l10n.greetingAfternoon,
      ChatGreetingPeriod.evening => l10n.greetingEvening,
    };

    // Reserve room for the floating composer (~140 px mobile, ~100 px
    // desktop). Hide the suggestion grid when the keyboard is open.
    final composerReservedSpace = composerHeight > 0
        ? composerHeight
        : PlatformUI.isDesktop
        ? 100.0
        : 140.0;
    final keyboardOpen = MediaQuery.of(context).viewInsets.bottom > 0;

    final displayName = ref
        .watch(userDisplayNameProvider)
        .maybeWhen(data: (v) => v, orElse: () => null);
    final nightGreeting =
        period == ChatGreetingPeriod.night && displayName != null
        ? l10n.greetingNightNamed(displayName)
        : null;
    final nightNameStart = nightGreeting?.indexOf(displayName ?? '') ?? -1;
    final greetingStyle = AppTypography.displaySerif.copyWith(
      color: context.chroma.textPrimary,
    );

    return PixelField(
      count: AppPixelField.countEmptyChat,
      child: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            24,
            40,
            24,
            composerReservedSpace +
                24 +
                (composerHeight > 0
                    ? 0
                    : MediaQuery.of(context).viewPadding.bottom),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (nightGreeting != null && displayName != null)
                  AnimatedGreeting(
                    greeting: nightGreeting,
                    name: displayName,
                    nameRange: TextRange(
                      start: nightNameStart,
                      end: nightNameStart + displayName.length,
                    ),
                    style: greetingStyle,
                    nameColor: context.chroma.accentInk,
                  )
                else
                  AnimatedGreeting(
                    greeting: greeting,
                    name: displayName,
                    style: greetingStyle,
                    nameColor: context.chroma.accentInk,
                  ),
                const SizedBox(height: AppSpacing.s),
                TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: AppMotion.accessible(
                    context,
                    AppMotionFx.greetingSubtitleDelay +
                        AppMotionFx.greetingChar,
                  ),
                  curve: Curves.linear,
                  builder: (context, progress, child) => Opacity(
                    opacity: const Interval(
                      .4,
                      1,
                      curve: AppMotion.easeOut,
                    ).transform(progress),
                    child: child,
                  ),
                  child: Text(
                    period == ChatGreetingPeriod.night
                        ? l10n.greetingNightSubtitle
                        : l10n.whatExploringToday,
                    textAlign: TextAlign.start,
                    style: AppTypography.chatBody.copyWith(
                      fontSize: 14,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ),
                if (!keyboardOpen) ...[
                  const SizedBox(height: 24),
                  GridView.count(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    crossAxisCount: 2,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    mainAxisExtent:
                        120 * MediaQuery.textScalerOf(context).scale(1),
                    children: [
                      StaggeredReveal(
                        index: 8,
                        child: _SuggestionCard(
                          icon: AppIcons.autoAwesome,
                          iconColor: context.chroma.accentInk,
                          iconBg: context.chroma.surfaceRaised,
                          title: l10n.writeAStory,
                          description: l10n.writeAStoryDesc,
                          onTap: () =>
                              ref
                                      .read(suggestionPrefillProvider.notifier)
                                      .state =
                                  l10n.writeAStoryPrefill,
                        ),
                      ),
                      StaggeredReveal(
                        index: 9,
                        child: _SuggestionCard(
                          icon: AppIcons.psychologyOutlined,
                          iconColor: context.chroma.accentInk,
                          iconBg: context.chroma.surfaceRaised,
                          title: l10n.explainATopic,
                          description: l10n.explainATopicDesc,
                          onTap: () =>
                              ref
                                      .read(suggestionPrefillProvider.notifier)
                                      .state =
                                  l10n.explainATopicPrefill,
                        ),
                      ),
                      StaggeredReveal(
                        index: 10,
                        child: _SuggestionCard(
                          icon: AppIcons.code,
                          iconColor: context.chroma.accentInk,
                          iconBg: context.chroma.surfaceRaised,
                          title: l10n.helpWithCode,
                          description: l10n.helpWithCodeDesc,
                          onTap: () =>
                              ref
                                      .read(suggestionPrefillProvider.notifier)
                                      .state =
                                  l10n.helpWithCodePrefill,
                        ),
                      ),
                      StaggeredReveal(
                        index: 11,
                        child: _SuggestionCard(
                          icon: AppIcons.description,
                          iconColor: context.chroma.accentInk,
                          iconBg: context.chroma.surfaceRaised,
                          title: l10n.summarizeText,
                          description: l10n.summarizeTextDesc,
                          onTap: () =>
                              ref
                                      .read(suggestionPrefillProvider.notifier)
                                      .state =
                                  l10n.summarizeTextPrefill,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SuggestionCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final Color iconBg;
  final String title;
  final String description;
  final VoidCallback onTap;

  const _SuggestionCard({
    required this.icon,
    required this.iconColor,
    required this.iconBg,
    required this.title,
    required this.description,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.suggestion,
      onTap: onTap,
      semanticLabel: title,
      builder: (context, state, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedSlide(
              duration: AppMotion.accessible(context, AppMotion.med),
              curve: AppMotion.easeSpring,
              offset: state.hovered
                  ? const Offset(2 / 28, -2 / 28)
                  : Offset.zero,
              child: AnimatedRotation(
                duration: AppMotion.accessible(context, AppMotion.med),
                curve: AppMotion.easeSpring,
                turns: state.hovered ? -8 / 360 : 0.0,
                child: Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: iconBg,
                    borderRadius: AppRadius.rS,
                  ),
                  child: Icon(icon, size: 16, color: iconColor),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.settingsTitle.copyWith(
                fontWeight: FontWeight.w600,
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: 2),
            Flexible(
              child: Text(
                description,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textTertiary,
                  height: 1.35,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

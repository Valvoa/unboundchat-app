// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/utils/legal_document_launcher.dart';
import '../../../../shared/widgets/open_rail/kit/option_card.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../data/onboarding_admission_provider.dart';
import 'onboarding_admission_notice.dart';
import 'onboarding_illustrations.dart';
import '../../../e2e/presentation/add_code_page.dart';

enum OnboardingPageKind { language, welcome, start }

// Keep the fallback explicit so production and the test font use the same family.
const onboardingScriptFontFallback = <String>['Noto Sans Arabic'];

bool onboardingHasNonLatin(String text) => RegExp(
  r'[^\p{Script=Latin}\p{Script=Common}\p{Script=Inherited}]',
  unicode: true,
).hasMatch(text);

/// The paged copy. The wide artwork stays mounted in [OnboardingScreen].
class OnboardingPage extends StatefulWidget {
  const OnboardingPage({
    required this.kind,
    required this.activeLocale,
    required this.onLanguageSelected,
    required this.benefits,
    required this.noAccountRequired,
    this.manualOffered = false,
    this.freeChatOffered = false,
    this.chatOffered = true,
    this.admissionFailure,
    this.admissionRetryBusy = false,
    this.onAdmissionRetry,
    this.routingChoice,
    this.onConnect,
    this.onChat,
    this.onApiKey,
    this.onAddCodePaired,
    this.forward = true,
    this.replay = -1,
    this.heroWidth,
    super.key,
  });

  final OnboardingPageKind kind;
  final Locale activeLocale;
  final ValueChanged<Locale> onLanguageSelected;
  final List<(IconData, String)> benefits;
  final String noAccountRequired;
  final bool manualOffered;
  final bool freeChatOffered;
  final bool chatOffered;
  final OnboardingAdmissionFailure? admissionFailure;
  final bool admissionRetryBusy;
  final VoidCallback? onAdmissionRetry;
  final String? routingChoice;
  final VoidCallback? onConnect;
  final VoidCallback? onChat;
  final VoidCallback? onApiKey;
  final VoidCallback? onAddCodePaired;
  final bool forward;
  final int replay;
  final double? heroWidth;

  static String caption(OnboardingPageKind kind, AppLocalizations l10n) =>
      switch (kind) {
        OnboardingPageKind.language => l10n.chooseYourLanguage,
        OnboardingPageKind.welcome => l10n.welcomeToUnboundChat,
        OnboardingPageKind.start => l10n.onboardingStartCaption,
      };

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage>
    with SingleTickerProviderStateMixin {
  late int _playedReplay;
  late final AnimationController _entrance = AnimationController(
    vsync: this,
    duration: AppMotionFx.onboardingPage,
    value: widget.replay < 0 ? 1 : 0,
  );

  @override
  void initState() {
    super.initState();
    _playedReplay = widget.replay;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _entrance.value = 1;
    } else if (_entrance.value == 0) {
      _entrance.forward();
    }
  }

  @override
  void didUpdateWidget(OnboardingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.replay >= 0 && widget.replay != oldWidget.replay) {
      _playedReplay = widget.replay;
      if (AppMotion.reduce(context)) {
        _entrance.value = 1;
      } else {
        _entrance.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _entrance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (hero, accent, body) = switch (widget.kind) {
      OnboardingPageKind.language => (
        l10n.onboardingHeroLanguage,
        l10n.onboardingHeroLanguageAccent,
        l10n.onboardingBodyLanguage,
      ),
      OnboardingPageKind.welcome => (
        l10n.onboardingHeroWelcome,
        l10n.onboardingHeroWelcomeAccent,
        l10n.onboardingBodyWelcome,
      ),
      OnboardingPageKind.start => (
        l10n.onboardingHeroStart,
        l10n.onboardingHeroStartAccent,
        l10n.onboardingBodyStart,
      ),
    };
    return LayoutBuilder(
      builder: (context, size) {
        final reduce = AppMotion.reduce(context);
        final copy = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.heroWidth == null) const SizedBox(height: 48),
            _Hero(
              plain: hero,
              accent: accent,
              width: widget.heroWidth ?? size.maxWidth,
              replay: widget.replay,
            ),
            const SizedBox(height: 20),
            KeyedSubtree(
              key: ValueKey('body-$_playedReplay'),
              child: _body(context, body, _playedReplay >= 0),
            ),
            const SizedBox(height: 24),
            switch (widget.kind) {
              OnboardingPageKind.language => SizedBox(
                height: 300,
                child: LanguageGrid(
                  activeLocale: widget.activeLocale,
                  onSelect: widget.onLanguageSelected,
                ),
              ),
              OnboardingPageKind.welcome => KeyedSubtree(
                key: ValueKey('benefits-$_playedReplay'),
                child: _Benefits(
                  items: widget.benefits,
                  entrance: _playedReplay >= 0,
                ),
              ),
              OnboardingPageKind.start => KeyedSubtree(
                key: ValueKey('start-$_playedReplay'),
                child: Column(
                  children: [
                    if (widget.admissionRetryBusy ||
                        widget.admissionFailure ==
                            OnboardingAdmissionFailure.temporary ||
                        widget.admissionFailure ==
                            OnboardingAdmissionFailure.structural) ...[
                      OnboardingAdmissionNotice(
                        temporary:
                            widget.admissionRetryBusy ||
                            widget.admissionFailure ==
                                OnboardingAdmissionFailure.temporary,
                        busy: widget.admissionRetryBusy,
                        onRetry: widget.onAdmissionRetry,
                      ),
                      const SizedBox(height: AppSpacing.l),
                    ],
                    _StartChoices(
                      manualOffered: widget.manualOffered,
                      freeChatOffered: widget.freeChatOffered,
                      chatOffered: widget.chatOffered,
                      routingChoice: widget.routingChoice,
                      onConnect: widget.onConnect,
                      onChat: widget.onChat,
                      onApiKey: widget.onApiKey,
                      entrance: _playedReplay >= 0,
                    ),
                    AddCodeEntryRow(onPaired: widget.onAddCodePaired),
                  ],
                ),
              ),
            },
            if (widget.kind == OnboardingPageKind.welcome) ...[
              const SizedBox(height: 20),
              _WelcomeNotes(noAccountRequired: widget.noAccountRequired),
            ],
          ],
        );
        final rtl = Directionality.of(context) == TextDirection.rtl;
        final sign = (widget.forward ? 1.0 : -1.0) * (rtl ? -1.0 : 1.0);
        return SingleChildScrollView(
          padding: EdgeInsetsDirectional.fromSTEB(
            widget.heroWidth == null ? 28 : 0,
            20,
            // The phone layout's 28 already clears any scrollbar.
            widget.heroWidth == null
                ? 28
                : onboardingDesktopScrollbarGutter(context),
            20,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0, size.maxHeight - 40),
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: AnimatedBuilder(
                animation: _entrance,
                child: copy,
                builder: (context, child) {
                  final progress = reduce
                      ? 1.0
                      : AppMotion.easeOut.transform(_entrance.value);
                  return Opacity(
                    opacity: progress,
                    child: Transform.translate(
                      offset: Offset(40 * sign * (1 - progress), 0),
                      child: child,
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

/// End-edge space the wide layout reserves for the desktop scrollbar plus
/// a clear gap before it, so the copy never sits under or against the bar.
///
/// Material's scroll behavior adds a vertical scrollbar only on Linux, macOS
/// and Windows. Its thickness comes from the app scrollbar theme in
/// `lib/core/config/theme.dart`, plus Material's 2 px desktop margin. The
/// gap is [AppSpacing.m]: wider than the [AppSpacing.s] between the start
/// cards, so the bar reads as outside the card stack, not as one more item.
/// The onboarding screen widens its column by the same amount into the outer
/// margin, so the cards keep their width and their end edge stays aligned
/// with "Back".
double onboardingDesktopScrollbarGutter(BuildContext context) {
  switch (ScrollConfiguration.of(context).getPlatform(context)) {
    case TargetPlatform.linux:
    case TargetPlatform.macOS:
    case TargetPlatform.windows:
      final theme = Theme.of(context).scrollbarTheme;
      final thickness = theme.thickness?.resolve(const <WidgetState>{}) ?? 8;
      return thickness + (theme.crossAxisMargin ?? 2) + AppSpacing.m;
    case TargetPlatform.android:
    case TargetPlatform.fuchsia:
    case TargetPlatform.iOS:
      return 0;
  }
}

Widget _body(BuildContext context, String text, bool entrance) {
  final child = Text(
    text,
    style: Theme.of(
      context,
    ).textTheme.bodyLarge?.copyWith(color: context.chroma.textSecondary),
  );
  if (!entrance || AppMotion.reduce(context)) return child;
  return child.animate().fadeIn(
    duration: AppMotionFx.onboardingBody,
    delay: AppMotionFx.onboardingBodyDelay,
  );
}

Widget _stagger(
  BuildContext context,
  Widget child,
  Duration delay, {
  required bool entrance,
}) {
  if (!entrance || AppMotion.reduce(context)) return child;
  return child
      .animate()
      .fadeIn(duration: AppMotion.slow, delay: delay)
      .moveY(begin: 6, end: 0, duration: AppMotion.slow);
}

class _WelcomeNotes extends StatelessWidget {
  const _WelcomeNotes({required this.noAccountRequired});

  final String noAccountRequired;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final color = context.chroma.textTertiary;
    const page = ProjectPage.sourceCode;

    Widget line(IconData icon, String text, {bool link = false}) => Row(
      mainAxisSize: link ? MainAxisSize.min : MainAxisSize.max,
      children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: 8),
        Flexible(
          child: Text.rich(
            TextSpan(
              text: text,
              children: [
                if (link) ...[
                  // Keep the inline arrow with the final word.
                  const TextSpan(text: '\u2060'),
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(
                        start: AppSpacing.xs,
                      ),
                      child: Icon(
                        AppIcons.arrowOutward,
                        size: 14,
                        color: color,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            style: AppTypography.supporting.copyWith(color: color),
          ),
        ),
      ],
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        line(AppIcons.userX, noAccountRequired),
        Semantics(
          link: true,
          label: '${l10n.onboardingOpenSource} ${l10n.opensInBrowser}',
          child: Interactive(
            style: InteractiveStyle.action,
            padding: EdgeInsets.zero,
            onTap: () => openPublishedPage(context, page, page.url),
            child: ExcludeSemantics(
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: AppLayout.hitTarget,
                ),
                child: line(
                  AppIcons.code,
                  l10n.onboardingOpenSource,
                  link: true,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Hero extends StatefulWidget {
  const _Hero({
    required this.plain,
    required this.accent,
    required this.width,
    required this.replay,
  });
  final String plain;
  final String accent;
  final double width;
  final int replay;

  @override
  State<_Hero> createState() => _HeroState();
}

class _HeroState extends State<_Hero> with SingleTickerProviderStateMixin {
  Map<int, Size> _wordSizes = const {};
  late final AnimationController _rise = AnimationController(
    vsync: this,
    duration: _totalDuration(widget.plain),
  );

  static Duration _totalDuration(String text) =>
      AppMotionFx.onboardingHeroDelay +
      AppMotionFx.onboardingHero +
      AppMotionFx.onboardingHeroStagger * text.characters.length;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _measureWordSizes();
    if (widget.replay < 0 || AppMotion.reduce(context)) {
      _rise.value = 1;
    } else if (_rise.value == 0) {
      _rise.forward();
    }
  }

  @override
  void didUpdateWidget(_Hero oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.plain != oldWidget.plain ||
        widget.accent != oldWidget.accent ||
        widget.width != oldWidget.width) {
      _measureWordSizes();
    }
    if (widget.plain != oldWidget.plain ||
        (widget.replay >= 0 && widget.replay != oldWidget.replay)) {
      _rise.duration = _totalDuration(widget.plain);
      if (AppMotion.reduce(context)) {
        _rise.value = 1;
      } else {
        _rise.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _rise.dispose();
    super.dispose();
  }

  void _measureWordSizes() {
    final style = _heroStyle();
    final accentStart = widget.plain.indexOf(widget.accent);
    final sizes = <int, Size>{};
    for (final match in RegExp(
      r'\s+|\S+',
      unicode: true,
    ).allMatches(widget.plain)) {
      final word = match.group(0)!;
      if (word.trim().isEmpty) continue;
      final accented =
          accentStart >= 0 &&
          match.start >= accentStart &&
          match.start < accentStart + widget.accent.length;
      final painter = TextPainter(
        text: TextSpan(
          text: word,
          style: accented
              ? style.copyWith(
                  color: context.chroma.accentInk,
                  fontStyle: FontStyle.italic,
                )
              : style,
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      sizes[match.start] = painter.size;
      painter.dispose();
    }
    _wordSizes = sizes;
  }

  @override
  Widget build(BuildContext context) {
    final style = _heroStyle();
    final accentStart = widget.plain.indexOf(widget.accent);
    Widget staticHero() {
      final spans = accentStart < 0
          ? <InlineSpan>[TextSpan(text: widget.plain)]
          : <InlineSpan>[
              TextSpan(text: widget.plain.substring(0, accentStart)),
              TextSpan(
                text: widget.accent,
                style: style.copyWith(
                  color: context.chroma.accentInk,
                  fontStyle: FontStyle.italic,
                ),
              ),
              TextSpan(
                text: widget.plain.substring(
                  accentStart + widget.accent.length,
                ),
              ),
            ];
      return Text.rich(
        TextSpan(style: style, children: spans),
        key: const ValueKey('onboarding_hero_text'),
        textDirection: Directionality.of(context),
      );
    }

    return Semantics(
      label: widget.plain,
      child: ExcludeSemantics(
        child: AnimatedBuilder(
          animation: _rise,
          builder: (context, _) {
            if (_rise.isCompleted || AppMotion.reduce(context)) {
              return staticHero();
            }
            final spans = <InlineSpan>[];
            final safeGlyphs = RegExp(
              r'^[\p{Script=Latin}\p{Script=Greek}\p{Script=Cyrillic}\p{P}\p{N}]+$',
              unicode: true,
            );
            var glyphIndex = 0;
            final elapsed = _rise.value * _rise.duration!.inMicroseconds;
            Widget animatedGlyph(String text, TextStyle glyphStyle, int index) {
              final start =
                  AppMotionFx.onboardingHeroDelay.inMicroseconds +
                  AppMotionFx.onboardingHeroStagger.inMicroseconds * index;
              final progress =
                  ((elapsed - start) /
                          AppMotionFx.onboardingHero.inMicroseconds)
                      .clamp(0.0, 1.0);
              final eased = AppMotion.easeOut.transform(progress);
              return Opacity(
                opacity: eased,
                child: Transform.translate(
                  offset: Offset(0, glyphStyle.fontSize! * .4 * (1 - eased)),
                  child: Transform.rotate(
                    angle: 4 * math.pi / 180 * (1 - eased),
                    child: Text(text, style: glyphStyle),
                  ),
                ),
              );
            }

            TextStyle styleAt(int offset) =>
                accentStart >= 0 &&
                    offset >= accentStart &&
                    offset < accentStart + widget.accent.length
                ? style.copyWith(
                    color: context.chroma.accentInk,
                    fontStyle: FontStyle.italic,
                  )
                : style;

            final maxWordWidth = math.min(
              widget.width,
              MediaQuery.sizeOf(context).width - 56,
            );

            for (final match in RegExp(
              r'\s+|\S+',
              unicode: true,
            ).allMatches(widget.plain)) {
              final word = match.group(0)!;
              if (word.trim().isEmpty) {
                spans.add(TextSpan(text: word, style: styleAt(match.start)));
                glyphIndex += word.characters.length;
                continue;
              }
              final startIndex = glyphIndex;
              final wordSize = _wordSizes[match.start]!;
              if (wordSize.width > maxWordWidth) {
                spans.add(TextSpan(text: word, style: styleAt(match.start)));
                glyphIndex += word.characters.length;
                continue;
              }
              Widget child;
              if (safeGlyphs.hasMatch(word)) {
                var offset = match.start;
                final glyphs = <Widget>[];
                for (final glyph in word.characters) {
                  glyphs.add(animatedGlyph(glyph, styleAt(offset), glyphIndex));
                  offset += glyph.length;
                  glyphIndex++;
                }
                child = SizedBox(
                  width: wordSize.width,
                  height: wordSize.height,
                  child: FittedBox(
                    fit: BoxFit.fill,
                    alignment: AlignmentDirectional.centerStart,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: glyphs,
                    ),
                  ),
                );
              } else {
                child = animatedGlyph(word, styleAt(match.start), startIndex);
                glyphIndex += word.characters.length;
              }
              spans.add(
                WidgetSpan(
                  alignment: PlaceholderAlignment.baseline,
                  baseline: TextBaseline.alphabetic,
                  child: child,
                ),
              );
            }
            return Text.rich(
              TextSpan(children: spans),
              key: const ValueKey('onboarding_hero_text'),
              textDirection: Directionality.of(context),
            );
          },
        ),
      ),
    );
  }

  TextStyle _heroStyle() {
    final base = AppTypography.heroSerif(widget.width);
    final hasNonLatin = onboardingHasNonLatin(widget.plain);
    return base.copyWith(
      color: context.chroma.textPrimary,
      fontFamily: hasNonLatin ? AppTypography.fontFamily : null,
      fontFamilyFallback: hasNonLatin ? onboardingScriptFontFallback : null,
    );
  }
}

class _Benefits extends StatelessWidget {
  const _Benefits({required this.items, required this.entrance});
  final List<(IconData, String)> items;
  final bool entrance;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final entry in items.asMap().entries)
        _stagger(
          context,
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                Container(
                  width: 30,
                  height: 30,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: context.chroma.surface,
                    border: Border.all(color: context.chroma.borderSubtle),
                    borderRadius: AppRadius.rS,
                  ),
                  child: Icon(
                    entry.value.$1,
                    size: 16,
                    color: context.chroma.accentInk,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    entry.value.$2,
                    style: AppTypography.rowTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          AppMotionFx.onboardingBenefitDelay +
              AppMotionFx.onboardingBenefitStagger * entry.key,
          entrance: entrance,
        ),
    ],
  );
}

class _StartChoices extends StatelessWidget {
  const _StartChoices({
    required this.manualOffered,
    required this.freeChatOffered,
    required this.chatOffered,
    required this.routingChoice,
    required this.onConnect,
    required this.onChat,
    required this.onApiKey,
    required this.entrance,
  });

  final bool manualOffered;
  final bool freeChatOffered;
  final bool chatOffered;
  final String? routingChoice;
  final VoidCallback? onConnect;
  final VoidCallback? onChat;
  final VoidCallback? onApiKey;
  final bool entrance;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    Widget card(bool chat, int index) {
      final title = chat
          ? l10n.onboardingStartChat
          : l10n.onboardingStartConnect;
      final choice = chat
          ? (freeChatOffered ? 'start_chat' : 'api_key')
          : 'agent_pairing';
      return _stagger(
        context,
        Semantics(
          label: title,
          button: true,
          enabled: (chat ? onChat : onConnect) != null,
          value: routingChoice == choice ? l10n.loading : null,
          onTap: chat ? onChat : onConnect,
          excludeSemantics: true,
          child: OptionCard(
            icon: chat ? AppIcons.chat : AppIcons.terminal,
            title: title,
            description: chat
                ? (freeChatOffered
                      ? l10n.onboardingStartChatFreeDescription
                      : l10n.onboardingStartChatKeyDescription)
                : l10n.onboardingStartConnectDescription,
            busy: routingChoice == choice,
            trailing: SizedBox.square(
              dimension: 24,
              child: Center(
                child: routingChoice == choice
                    ? const PixelHopIndicator(scale: .5)
                    : Icon(
                        AppIcons.chevronRight,
                        size: 18,
                        color: context.chroma.textTertiary,
                      ),
              ),
            ),
            onTap: chat ? onChat : onConnect,
          ),
        ),
        AppMotionFx.onboardingBenefitDelay +
            AppMotionFx.onboardingBenefitStagger * index,
        entrance: entrance,
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (chatOffered) card(true, 0),
        if (manualOffered) ...[
          if (chatOffered) const SizedBox(height: AppSpacing.s),
          card(false, chatOffered ? 1 : 0),
        ],
        if (chatOffered && freeChatOffered) ...[
          const SizedBox(height: AppSpacing.m),
          Opacity(
            opacity: routingChoice != null ? .55 : 1,
            child: TextButton(
              onPressed: onApiKey,
              style: TextButton.styleFrom(
                alignment: AlignmentDirectional.centerStart,
                minimumSize: const Size(0, 48),
              ),
              child: Row(
                children: [
                  const Icon(AppIcons.key, size: 16),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(child: Text(l10n.onboardingStartHaveKey)),
                  const Icon(AppIcons.chevronRight, size: 16),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';

import '../../../../core/config/locale_provider.dart';
import '../../../../core/config/motion.dart';
import '../../../../shared/widgets/open_rail/kit/radio_card.dart';

/// Live language choices used by the conditional first onboarding step.
class LanguageGrid extends StatefulWidget {
  const LanguageGrid({
    required this.activeLocale,
    required this.onSelect,
    super.key,
  });

  final Locale activeLocale;
  final ValueChanged<Locale> onSelect;

  @override
  State<LanguageGrid> createState() => _LanguageGridState();
}

class _LanguageGridState extends State<LanguageGrid> {
  bool _reveal = true;
  Timer? _revealTimer;

  @override
  void initState() {
    super.initState();
    _revealTimer = Timer(
      AppMotionFx.onboardingLanguageDelay +
          AppMotionFx.onboardingLanguageStagger * 8 +
          AppMotion.slow,
      () {
        if (mounted) setState(() => _reveal = false);
      },
    );
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final locales = [
      const Locale('en'),
      ...AppLocales.supportedLocales.where(
        (locale) => locale.languageCode != 'en',
      ),
    ];
    return ListView.separated(
      itemCount: locales.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final locale = locales[index];
        final card = RadioCard<Locale>(
          value: locale,
          groupValue: widget.activeLocale,
          title: AppLocales.getDisplayName(locale),
          subtitle: AppLocales.getEnglishName(locale),
          onChanged: widget.onSelect,
        );
        if (AppMotion.reduce(context) || !_reveal || index >= 8) return card;
        return card
            .animate()
            .fadeIn(
              duration: AppMotion.slow,
              delay:
                  AppMotionFx.onboardingLanguageDelay +
                  AppMotionFx.onboardingLanguageStagger * index,
            )
            .moveY(begin: 6, end: 0, duration: AppMotion.slow);
      },
    );
  }
}

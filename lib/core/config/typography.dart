// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Premium typography system built on the Inter font family.
///
/// Inter is a humanist sans-serif designed for screens, with a tall
/// x-height and open apertures for excellent legibility at small sizes.
///
/// Letter-spacing strategy:
/// - Headlines: tighter (-0.3px) — large text looks better optically tight
/// - Body: default (0) — optimized for reading
/// - Labels: slightly open (+0.1px) — improves small-size readability
///
/// Weight mapping:
/// - w300 (Light): display text, decorative headings
/// - w400 (Regular): body text, default
/// - w500 (Medium): subtitles, emphasized body
/// - w600 (SemiBold): titles, section headers
/// - w700 (Bold): buttons, strong emphasis
/// - w800 (ExtraBold): hero text, branding
class AppTypography {
  AppTypography._();

  static const String fontFamily = 'Inter';

  /// Used only when the primary sans, serif or code face lacks a glyph.
  /// Applied once at theme level (`AppTheme`), so styles keep inheriting
  /// any other fallback a surrounding theme supplies.
  static const emojiFallback = ['NotoColorEmoji'];

  /// Deferred until the licence page opens; startup does not read the asset.
  static void registerFontLicenses() {
    LicenseRegistry.addLicense(() async* {
      yield LicenseEntryWithLineBreaks(const [
        'Noto Color Emoji',
      ], await rootBundle.loadString('assets/licenses/NotoEmoji-OFL.txt'));
      yield LicenseEntryWithLineBreaks(const [
        'Noto Sans Arabic',
        'Noto Sans Hebrew',
        'Noto Sans Devanagari',
        'Noto Sans Thai',
        'Noto Sans SC',
        'Noto Sans KR',
      ], await rootBundle.loadString('assets/fonts/pdf/OFL.txt'));
    });
  }

  // ============ Semantic component roles (design language v2) ============
  // Colors stay at the call site so the same role works on every semantic
  // surface. Prefer these over rebuilding fontSize/weight tuples ad hoc.

  /// Screen and sheet title.
  static const TextStyle screenTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 20,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.2,
    height: 1.25,
  );

  /// Section heading inside a screen.
  static const TextStyle sectionTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w600,
    height: 1.3,
  );

  /// Primary label in compact controls and selection rows.
  static const TextStyle controlLabel = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15,
    fontWeight: FontWeight.w600,
    height: 1.3,
  );

  /// Secondary value at the trailing edge of a control row.
  static const TextStyle controlValue = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w400,
    height: 1.35,
  );

  /// Compact chip/button label.
  static const TextStyle compactLabel = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w500,
    height: 1.3,
  );

  /// Supporting or explanatory copy below a control label.
  static const TextStyle supporting = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w400,
    height: 1.4,
  );

  /// Dense uppercase badge label.
  static const TextStyle badge = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 10,
    fontWeight: FontWeight.w700,
    letterSpacing: 0.4,
    height: 1.2,
  );

  // ============ Letter Spacing ============

  /// Tight tracking for large display text
  static const double trackingTight = -0.3;

  /// Default tracking for body text
  static const double trackingNormal = 0.0;

  /// Open tracking for small labels and captions
  static const double trackingWide = 0.1;

  // ============ Line Heights ============

  /// Compact line height for display/headline text
  static const double heightDisplay = 1.2;

  /// Standard line height for body text
  static const double heightBody = 1.5;

  /// Relaxed line height for small/caption text
  static const double heightSmall = 1.6;

  /// Build the complete TextTheme with Inter styling.
  ///
  /// Uses Material 3 type scale with refined letter-spacing,
  /// line-height, and weight choices for a premium feel.
  static TextTheme buildTextTheme() {
    return const TextTheme(
      // Display — Light weight, tight tracking for elegance
      displayLarge: TextStyle(
        fontFamily: fontFamily,
        fontSize: 57,
        fontWeight: FontWeight.w300,
        letterSpacing: trackingTight,
        height: heightDisplay,
      ),
      displayMedium: TextStyle(
        fontFamily: fontFamily,
        fontSize: 45,
        fontWeight: FontWeight.w300,
        letterSpacing: trackingTight,
        height: heightDisplay,
      ),
      displaySmall: TextStyle(
        fontFamily: fontFamily,
        fontSize: 36,
        fontWeight: FontWeight.w300,
        letterSpacing: trackingTight,
        height: heightDisplay,
      ),

      // Headline — Regular to SemiBold, tight tracking
      headlineLarge: TextStyle(
        fontFamily: fontFamily,
        fontSize: 32,
        fontWeight: FontWeight.w400,
        letterSpacing: trackingTight,
        height: heightDisplay,
      ),
      headlineMedium: TextStyle(
        fontFamily: fontFamily,
        fontSize: 28,
        fontWeight: FontWeight.w400,
        letterSpacing: trackingTight,
        height: heightDisplay,
      ),
      headlineSmall: TextStyle(
        fontFamily: fontFamily,
        fontSize: 24,
        fontWeight: FontWeight.w600,
        letterSpacing: trackingTight,
        height: heightDisplay,
      ),

      // Title — SemiBold for clear hierarchy
      titleLarge: TextStyle(
        fontFamily: fontFamily,
        fontSize: 22,
        fontWeight: FontWeight.w600,
        letterSpacing: trackingNormal,
        height: 1.3,
      ),
      titleMedium: TextStyle(
        fontFamily: fontFamily,
        fontSize: 16,
        fontWeight: FontWeight.w600,
        letterSpacing: trackingNormal,
        height: 1.4,
      ),
      titleSmall: TextStyle(
        fontFamily: fontFamily,
        fontSize: 14,
        fontWeight: FontWeight.w500,
        letterSpacing: trackingNormal,
        height: 1.4,
      ),

      // Body — Regular/Medium, optimized for reading
      bodyLarge: TextStyle(
        fontFamily: fontFamily,
        fontSize: 16,
        fontWeight: FontWeight.w400,
        letterSpacing: trackingNormal,
        height: heightBody,
      ),
      bodyMedium: TextStyle(
        fontFamily: fontFamily,
        fontSize: 14,
        fontWeight: FontWeight.w400,
        letterSpacing: trackingNormal,
        height: heightBody,
      ),
      bodySmall: TextStyle(
        fontFamily: fontFamily,
        fontSize: 12,
        fontWeight: FontWeight.w400,
        letterSpacing: trackingNormal,
        height: heightSmall,
      ),

      // Label — Medium/SemiBold, slightly open tracking
      labelLarge: TextStyle(
        fontFamily: fontFamily,
        fontSize: 14,
        fontWeight: FontWeight.w600,
        letterSpacing: trackingWide,
        height: heightSmall,
      ),
      labelMedium: TextStyle(
        fontFamily: fontFamily,
        fontSize: 12,
        fontWeight: FontWeight.w500,
        letterSpacing: trackingWide,
        height: heightSmall,
      ),
      labelSmall: TextStyle(
        fontFamily: fontFamily,
        fontSize: 11,
        fontWeight: FontWeight.w500,
        letterSpacing: trackingWide,
        height: heightSmall,
      ),
    );
  }

  // ============ Redesign — editorial display & mono ============
  // Used sparingly: empty-state greeting, Pro card headline/price, code
  // blocks and tags. Requires Instrument Serif + JetBrains Mono fonts in
  // assets/fonts/ (declared in pubspec.yaml).

  /// Empty-state greeting ("Good morning, …").
  static const TextStyle displaySerif = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontWeight: FontWeight.w400,
    fontSize: 32,
    height: 1.1,
    letterSpacing: -0.32,
  );

  /// Pro card "UnboundChat Pro" headline.
  static const TextStyle proHeadlineSerif = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontWeight: FontWeight.w400,
    fontSize: 30,
    height: 1.05,
    letterSpacing: -0.30,
  );

  /// Pro card "$10" price.
  static const TextStyle proPriceSerif = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontWeight: FontWeight.w400,
    fontSize: 40,
    height: 1.0,
  );

  /// Tags, timestamps, model versions, code-block heads.
  static const TextStyle mono = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 12,
    letterSpacing: 0.48,
  );

  /// Onboarding hero, sized from its actual content column.
  static TextStyle heroSerif(double containerWidth) => TextStyle(
    fontFamily: 'InstrumentSerif',
    fontWeight: FontWeight.w400,
    fontSize: (containerWidth * .11).clamp(40.0, 64.0),
    height: 1,
    letterSpacing: -.6,
  );

  /// Open Rail stubTitleSerif type role.
  static const TextStyle stubTitleSerif = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontSize: 30,
    fontWeight: FontWeight.w400,
    height: 1.1,
    letterSpacing: -0.3,
  );

  /// Open Rail proHeroSerif type role.
  static const TextStyle proHeroSerif = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontSize: 40,
    fontWeight: FontWeight.w400,
    height: 1.05,
    letterSpacing: -0.3,
  );

  /// Open Rail statNumber type role.
  static const TextStyle statNumber = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontSize: 34,
    fontWeight: FontWeight.w400,
    height: 1,
    letterSpacing: -0.4,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  /// Open Rail tipAmount type role.
  static const TextStyle tipAmount = TextStyle(
    fontFamily: 'InstrumentSerif',
    fontSize: 32,
    fontWeight: FontWeight.w400,
  );

  /// Open Rail screenTitleDesktop type role.
  static const TextStyle screenTitleDesktop = TextStyle(
    fontFamily: fontFamily,
    fontSize: 18,
    fontWeight: FontWeight.w600,
    height: 1.25,
    letterSpacing: -0.2,
  );

  /// Open Rail listHeaderTitle type role.
  static const TextStyle listHeaderTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w700,
    letterSpacing: -0.16,
  );

  /// Open Rail sidebarTitle type role.
  static const TextStyle sidebarTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15,
    fontWeight: FontWeight.w700,
  );

  /// Open Rail sheetTitle type role.
  static const TextStyle sheetTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 17,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.17,
  );

  /// Open Rail kicker type role.
  static const TextStyle kicker = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 11,
    fontWeight: FontWeight.w400,
    letterSpacing: 0.9,
  );

  /// Open Rail sectionHeader type role.
  static const TextStyle sectionHeader = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 10,
    fontWeight: FontWeight.w700,
    letterSpacing: 0.88,
  );

  /// Open Rail chatBody type role.
  static const TextStyle chatBody = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15,
    fontWeight: FontWeight.w400,
    height: 1.55,
  );

  /// Open Rail userBubble type role.
  static const TextStyle userBubble = TextStyle(
    fontFamily: fontFamily,
    fontSize: 15,
    fontWeight: FontWeight.w400,
    height: 1.5,
  );

  /// Open Rail composerInput type role.
  static const TextStyle composerInput = TextStyle(
    fontFamily: fontFamily,
    fontSize: 16,
    fontWeight: FontWeight.w400,
    height: 1.4,
  );

  /// Open Rail rowTitle type role.
  static const TextStyle rowTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 14,
    fontWeight: FontWeight.w600,
    height: 1.3,
  );

  /// Open Rail rowTitleDense type role.
  static const TextStyle rowTitleDense = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w600,
    height: 1.3,
  );

  /// Open Rail settingsTitle type role.
  static const TextStyle settingsTitle = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13.5,
    fontWeight: FontWeight.w500,
    height: 1.3,
  );

  /// Open Rail note type role.
  static const TextStyle note = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12,
    fontWeight: FontWeight.w400,
    height: 1.5,
  );

  /// Open Rail metaMono type role.
  static const TextStyle metaMono = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 11,
    fontWeight: FontWeight.w400,
  );

  /// Open Rail tagMono type role.
  static const TextStyle tagMono = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 10,
    fontWeight: FontWeight.w500,
    height: 1.5,
    letterSpacing: 0.4,
  );

  /// Open Rail keyMono type role.
  static const TextStyle keyMono = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 13,
    fontWeight: FontWeight.w400,
    letterSpacing: 0.3,
  );

  /// Open Rail codeMono type role.
  static const TextStyle codeMono = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 12.5,
    fontWeight: FontWeight.w400,
    height: 1.6,
  );

  /// Open Rail bigCode type role.
  static const TextStyle bigCode = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 30,
    fontWeight: FontWeight.w400,
    letterSpacing: 6,
  );

  /// PIN keypad digit.
  static const TextStyle pinDigit = TextStyle(
    fontFamily: fontFamily,
    fontSize: 26,
    fontWeight: FontWeight.w300,
  );

  /// Open Rail pill label: filters, chips and choices (`.u-pill`).
  static const TextStyle pillLabel = TextStyle(
    fontFamily: fontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w500,
    height: 1.3,
  );

  /// Open Rail option-card description (`.u-opt small`).
  static const TextStyle optionDescription = TextStyle(
    fontFamily: fontFamily,
    fontSize: 12.5,
    fontWeight: FontWeight.w400,
    height: 1.45,
  );

  /// Open Rail stub / empty-state body copy (`.u-stub p`).
  static const TextStyle stubBody = TextStyle(
    fontFamily: fontFamily,
    fontSize: 14,
    fontWeight: FontWeight.w400,
    height: 1.5,
  );
}

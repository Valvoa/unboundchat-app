// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/accent_presets.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/motion.dart';
import '../../core/config/theme_provider.dart';
import '../../services/security/app_lock_service.dart';
import '../widgets/app_feedback.dart';
import '../widgets/open_rail/animated_ub_logo.dart';
import '../widgets/open_rail/pixel_fx.dart';
import '../widgets/open_rail/pixel_fx_host.dart';

/// Discoveries are kept only for the current app session.
enum EggId { logo, hop, word, pull, version, konami }

/// Keeps pull thresholds independent of scroll physics and input device.
class EggPullTracker {
  double _touchDistance = 0;
  double _wheelDistance = 0;
  DateTime? _wheelStart;

  bool touchOverscroll(double overscroll) {
    if (overscroll >= 0) return false;
    _touchDistance -= overscroll;
    if (_touchDistance < 110) return false;
    _touchDistance = 0;
    return true;
  }

  void touchEnded() => _touchDistance = 0;

  bool wheelScroll(double deltaY, DateTime now) {
    if (deltaY >= 0) return false;
    if (_wheelStart == null ||
        now.difference(_wheelStart!) > AppMotionFx.eggWheelWindow) {
      _wheelDistance = 0;
      _wheelStart = now;
    }
    _wheelDistance -= deltaY;
    if (_wheelDistance <= 900) return false;
    _wheelDistance = 0;
    return true;
  }
}

final eggClockProvider = Provider<DateTime Function()>((_) => DateTime.now);

final easterEggsProvider = NotifierProvider<EasterEggs, Set<EggId>>(
  EasterEggs.new,
);

/// Mount once below [PixelFxHost] so logos work on every route, including
/// onboarding before the list or chat has been opened.
class EasterEggsBridge extends ConsumerStatefulWidget {
  const EasterEggsBridge({required this.child, super.key});

  final Widget child;

  @override
  ConsumerState<EasterEggsBridge> createState() => _EasterEggsBridgeState();
}

class _EasterEggsBridgeState extends ConsumerState<EasterEggsBridge> {
  late final EasterEggs _eggs = ref.read(easterEggsProvider.notifier);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _eggs._attach(context);
  }

  @override
  Widget build(BuildContext context) => widget.child;

  @override
  void dispose() {
    _eggs._detach(context);
    super.dispose();
  }
}

/// Routes logo, text, pull, and keyboard discoveries to the shared FX layer.
class EasterEggs extends Notifier<Set<EggId>> {
  static const debounce = AppMotionFx.eggDebounce;
  static const _prismStep = AppMotionFx.konamiStep;
  static const _konami = <LogicalKeyboardKey>[
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.keyB,
    LogicalKeyboardKey.keyA,
  ];

  final _lastFired = <EggId, DateTime>{};
  BuildContext? _bridgeContext;
  final _keys = <LogicalKeyboardKey>[];
  final _prismTimers = <Timer>[];
  StreamSubscription<UbLogoEvent>? _logoEvents;
  DateTime? _ignoreLogoScatterUntil;

  @override
  Set<EggId> build() {
    _logoEvents = AnimatedUbLogo.events.listen((event) {
      if (event.kind == UbLogoEventKind.scatter &&
          _ignoreLogoScatterUntil != null &&
          ref.read(eggClockProvider)().isBefore(_ignoreLogoScatterUntil!)) {
        return;
      }
      final context = _activeContext;
      if (context == null || !context.mounted) return;
      if (event.kind == UbLogoEventKind.scatter) {
        trigger(EggId.logo, context);
      } else if (event.kind == UbLogoEventKind.hop) {
        trigger(EggId.hop, context);
      }
    });
    HardwareKeyboard.instance.addHandler(_handleKey);
    ref.onDispose(() {
      _logoEvents?.cancel();
      HardwareKeyboard.instance.removeHandler(_handleKey);
      for (final timer in _prismTimers) {
        timer.cancel();
      }
    });
    return <EggId>{};
  }

  /// The bridge supplies a context for global logo and keyboard events.
  void _attach(BuildContext context) => _bridgeContext = context;

  void _detach(BuildContext context) {
    if (identical(_bridgeContext, context)) _bridgeContext = null;
  }

  BuildContext? get _activeContext => _bridgeContext;

  /// Returns whether this input passed the per-egg debounce.
  bool trigger(EggId id, BuildContext context) {
    if (ref.read(isAppLockedProvider)) return false;
    final now = ref.read(eggClockProvider)();
    final previous = _lastFired[id];
    if (previous != null && now.difference(previous) < debounce) return false;
    _lastFired[id] = now;
    final first = !state.contains(id);
    state = {...state, id};

    switch (id) {
      case EggId.logo:
        _toast(context, first, AppLocalizations.of(context)?.eggLogoFound);
      case EggId.hop:
        break;
      case EggId.word:
        PixelFx.rain(context, PixelRain.word);
        _ignoreLogoScatterUntil = now.add(AppMotion.fast);
        AnimatedUbLogo.scatterAll();
        _toast(context, first, AppLocalizations.of(context)?.eggWordFound);
      case EggId.pull:
        PixelFx.rain(context, PixelRain.pull);
        _toast(context, first, AppLocalizations.of(context)?.eggPullFound);
      case EggId.version:
        PixelFx.rain(context, PixelRain.devMode);
      case EggId.konami:
        PixelFx.rain(context, PixelRain.prism);
        _cycleAccents();
        _toast(context, first, AppLocalizations.of(context)?.eggPrismFound);
    }
    return true;
  }

  void _toast(BuildContext context, bool first, String? message) {
    if (first && context.mounted && message != null) {
      AppFeedback.show(context, message: message, icon: AppIcons.sparkles);
    }
  }

  void _cycleAccents() {
    for (final timer in _prismTimers) {
      timer.cancel();
    }
    _prismTimers.clear();
    final seed = ref.read(themeSettingsProvider).seedColor;
    final current = AccentPresets.all.indexWhere(
      (preset) => preset.color == seed,
    );
    final start = (current + 1) % AccentPresets.all.length;
    ref.read(transientAccentProvider.notifier).state =
        AccentPresets.all[start].color;
    for (var i = 1; i < AccentPresets.all.length; i++) {
      _prismTimers.add(
        Timer(_prismStep * i, () {
          ref.read(transientAccentProvider.notifier).state =
              AccentPresets.all[(start + i) % AccentPresets.all.length].color;
        }),
      );
    }
    _prismTimers.add(
      Timer(_prismStep * AccentPresets.all.length, () {
        ref.read(transientAccentProvider.notifier).state = null;
      }),
    );
  }

  bool _handleKey(KeyEvent event) {
    if (ref.read(isAppLockedProvider)) {
      _keys.clear();
      return false;
    }
    if (event is! KeyDownEvent) return false;
    final focus = FocusManager.instance.primaryFocus?.context;
    if (focus?.widget is EditableText ||
        focus?.findAncestorWidgetOfExactType<EditableText>() != null) {
      _keys.clear();
      return false;
    }
    _keys.add(event.logicalKey);
    if (_keys.length > _konami.length) _keys.removeAt(0);
    if (_keys.length == _konami.length &&
        List.generate(
          _konami.length,
          (i) => _keys[i] == _konami[i],
        ).every((match) => match)) {
      _keys.clear();
      final context = _activeContext;
      if (context != null) trigger(EggId.konami, context);
    }
    return false;
  }
}

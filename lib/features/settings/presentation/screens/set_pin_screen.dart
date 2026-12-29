// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/log_events.dart';

import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/pixel_field.dart';
import '../../data/providers/settings_service_providers.dart';
import '../widgets/pin_pad.dart';

/// A full-screen PIN entry flow. Only a confirmed PIN reaches the service.
class SetPinScreen extends ConsumerStatefulWidget {
  const SetPinScreen({required this.forSetup, super.key});

  final bool forSetup;

  @override
  ConsumerState<SetPinScreen> createState() => _SetPinScreenState();
}

class _SetPinScreenState extends ConsumerState<SetPinScreen>
    with WidgetsBindingObserver {
  late final AppLockService _service;
  AppLockPinChangeProof? _changeProof;
  bool get _verifyingCurrent => !widget.forSetup && _changeProof == null;
  String _firstPin = '';
  String _entry = '';
  String? _error;
  bool _confirming = false;
  bool _saving = false;
  bool _committingMode = false;
  bool _wrong = false;
  bool _closed = false;
  bool _saved = false;
  int _authorityRevision = 0;
  bool _setupDiscarded = false;
  bool get _setupAbandoned => widget.forSetup && _setupDiscarded;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service = ref.read(appLockServiceProvider.notifier);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.paused ||
        (_saving && widget.forSetup) ||
        _setupAbandoned ||
        !mounted) {
      return;
    }
    // A running mismatch shake keeps the pad disabled; its timer re-enables it.
    setState(() {
      _authorityRevision++;
      _changeProof?.close();
      _changeProof = null;
      _firstPin = '';
      _entry = '';
      _confirming = false;
      _error = null;
    });
  }

  void _discardSetupOnce() {
    if (!widget.forSetup || _setupDiscarded || _saved) return;
    _setupDiscarded = true;
    unawaited(_service.discardUnconfirmedPinSetup());
  }

  @override
  void dispose() {
    _closed = true;
    _authorityRevision++;
    WidgetsBinding.instance.removeObserver(this);
    _discardSetupOnce();
    _changeProof?.close();
    _changeProof = null;
    _firstPin = '';
    _entry = '';
    super.dispose();
  }

  void _cancel() {
    if (_closed || _committingMode || (_saving && !widget.forSetup)) return;
    _closed = true;
    _firstPin = '';
    _entry = '';
    _discardSetupOnce();
    Navigator.of(context).pop(false);
  }

  void _back() {
    if (_saving && widget.forSetup && !_committingMode) {
      _cancel();
      return;
    }
    if (_saving) return;
    if (!_confirming) {
      _cancel();
      return;
    }
    setState(() {
      _confirming = false;
      _firstPin = '';
      _entry = '';
      _error = null;
    });
  }

  void _onDigit(String digit) {
    if (_saving || _wrong || _setupAbandoned || _entry.length >= 6) return;
    setState(() {
      _entry += digit;
      _error = null;
    });
  }

  void _onBackspace() {
    if (_saving || _wrong || _setupAbandoned || _entry.isEmpty) return;
    setState(() {
      _entry = _entry.substring(0, _entry.length - 1);
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_saving || _wrong || _closed || _setupAbandoned) return;
    final l10n = AppLocalizations.of(context)!;
    if (_entry.length < 4) {
      setState(() => _error = l10n.pinTooShort);
      return;
    }
    if (_verifyingCurrent) {
      setState(() => _saving = true);
      final currentPin = _entry;
      final revision = _authorityRevision;
      _entry = '';
      try {
        final proof = await _service.authorizePinChange(
          currentPin,
          requestIsCurrent: () =>
              mounted && !_closed && _authorityRevision == revision,
        );
        if (!mounted || _closed) {
          proof?.close();
          return;
        }
        setState(() {
          _changeProof = proof;
          _error = proof == null ? l10n.appLockUnlockFailed : null;
        });
      } catch (error) {
        if (mounted && !_closed) {
          setState(() => _error = l10n.appLockUnlockFailed);
        }
      } finally {
        if (mounted && !_closed) setState(() => _saving = false);
      }
      return;
    }
    if (!_confirming) {
      setState(() {
        _firstPin = _entry;
        _entry = '';
        _confirming = true;
        _error = null;
      });
      return;
    }
    if (_entry != _firstPin) {
      setState(() {
        _wrong = true;
        _error = l10n.pinsDoNotMatch;
      });
      await Future<void>.delayed(
        AppMotion.accessible(context, AppMotionFx.pinWrongClear),
      );
      if (!mounted || _closed) return;
      setState(() {
        _entry = '';
        _wrong = false;
      });
      return;
    }

    setState(() => _saving = true);
    final confirmedPin = _entry;
    final revision = _authorityRevision;
    try {
      final success = await bounded<bool>(
        () async {
          final saved = await _service.setPin(
            confirmedPin,
            forSetup: widget.forSetup,
            changeProof: _changeProof,
            requestIsCurrent: () =>
                mounted && !_closed && _authorityRevision == revision,
          );
          if (saved && widget.forSetup && !_closed && !_setupDiscarded) {
            if (mounted) setState(() => _committingMode = true);
            await _service.setMode(AppLockMode.pin);
          }
          return saved && !_setupDiscarded;
        }(),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.settingsAppLockPinSaveFailed,
      );
      if (!mounted || _closed) return;
      if (success) {
        _saved = true;
        _firstPin = '';
        _entry = '';
        Navigator.of(context).pop(true);
      } else {
        _showSaveError(l10n.failedToSetPin);
      }
      // log-hygiene: ignore bounded() logged settingsAppLockPinSaveFailed.
    } on TimeoutException {
      if (widget.forSetup) _discardSetupOnce();
      if (mounted && !_closed) {
        _showSaveError(l10n.appLockPinChangeOutcomeUnknown);
      }
      // log-hygiene: ignore bounded() logged settingsAppLockPinSaveFailed.
    } on AppLockPinUpdateOutcomeUnknownException {
      if (mounted && !_closed) {
        _showSaveError(l10n.appLockPinChangeOutcomeUnknown);
      }
      // log-hygiene: ignore bounded() logged settingsAppLockPinSaveFailed.
    } catch (saveError) {
      // `bounded` already logs the failure; show the user the result.
      if (mounted && !_closed) {
        _showSaveError(l10n.failedToSetPin);
      }
    } finally {
      if (mounted && !_closed) {
        setState(() {
          _saving = false;
          _committingMode = false;
        });
      }
    }
  }

  void _showSaveError(String error) {
    _changeProof?.close();
    _changeProof = null;
    setState(() {
      _firstPin = '';
      _entry = '';
      _confirming = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _back();
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _back},
        child: AppCanvas(
          tone: AppCanvasTone.atmospheric,
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: PixelField(
              child: SafeArea(
                child: Stack(
                  children: [
                    LayoutBuilder(
                      builder: (context, constraints) => SingleChildScrollView(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: constraints.maxHeight,
                          ),
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsetsDirectional.symmetric(
                                horizontal: AppSpacing.l,
                                vertical: AppSpacing.xxl,
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const AnimatedUbLogo(
                                    dimension: 88,
                                    intro: true,
                                    alive: true,
                                  ),
                                  const SizedBox(height: 36),
                                  Text(
                                    _verifyingCurrent
                                        ? l10n.enterYourPin
                                        : _confirming
                                        ? l10n.confirmPinTitle
                                        : l10n.setPin,
                                    style: AppTypography.stubTitleSerif
                                        .copyWith(
                                          color: context.chroma.textPrimary,
                                        ),
                                    textAlign: TextAlign.center,
                                  ),
                                  const SizedBox(height: 16),
                                  Semantics(
                                    liveRegion: _error != null,
                                    child: Text(
                                      _error ??
                                          (_verifyingCurrent
                                              ? l10n.enterYourPin
                                              : _confirming
                                              ? l10n.reenterPin
                                              : l10n.enterNewPin),
                                      style: AppTypography.stubBody.copyWith(
                                        color: _error == null
                                            ? context.chroma.textTertiary
                                            : context.chroma.danger,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                  const SizedBox(height: 24),
                                  PinPad(
                                    length: 6,
                                    entered: _entry.length,
                                    wrong: _wrong,
                                    enabled:
                                        !_saving && !_wrong && !_setupAbandoned,
                                    onDigit: _onDigit,
                                    onBackspace: _onBackspace,
                                    onSubmit: _submit,
                                    progressLabel: l10n.pinDigitsEntered(
                                      _entry.length,
                                      6,
                                    ),
                                    backspaceLabel: l10n.lockScreenBackspace,
                                  ),
                                  const SizedBox(height: AppSpacing.l),
                                  FilledButton(
                                    onPressed:
                                        _saving || _wrong || _setupAbandoned
                                        ? null
                                        : _submit,
                                    style: FilledButton.styleFrom(
                                      minimumSize: const Size(
                                        AppLayout.hitTarget * 2,
                                        AppLayout.hitTarget,
                                      ),
                                    ),
                                    child: Text(
                                      _confirming ? l10n.save : l10n.next,
                                    ),
                                  ),
                                  if (_confirming)
                                    TextButton(
                                      onPressed:
                                          (_saving && !widget.forSetup) ||
                                              _committingMode
                                          ? null
                                          : _cancel,
                                      style: TextButton.styleFrom(
                                        minimumSize: const Size(
                                          AppLayout.hitTarget,
                                          AppLayout.hitTarget,
                                        ),
                                      ),
                                      child: Text(l10n.cancel),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Align(
                      alignment: AlignmentDirectional.topStart,
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.m),
                        child: TextButton.icon(
                          onPressed:
                              (_saving && !widget.forSetup) || _committingMode
                              ? null
                              : _back,
                          style: TextButton.styleFrom(
                            minimumSize: const Size(
                              AppLayout.hitTarget,
                              AppLayout.hitTarget,
                            ),
                          ),
                          icon: Transform.flip(
                            flipX:
                                Directionality.of(context) == TextDirection.rtl,
                            child: const Icon(AppIcons.arrowBack),
                          ),
                          label: Text(_confirming ? l10n.back : l10n.cancel),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// SPDX-License-Identifier: MIT
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/anon_auth/bip39_wordlist.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/kit/shake.dart';
import 'dialog_primitives.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Verifies the user has backed up their recovery phrase by asking them
/// to fill three random word slots from a pool of correct + decoy words.
class RecoveryPhraseConfirmDialog extends StatefulWidget {
  final List<String> phrase;
  final Random? random;

  const RecoveryPhraseConfirmDialog({
    super.key,
    required this.phrase,
    this.random,
  });

  static Future<bool> show(BuildContext context, List<String> phrase) async {
    AppLogger.instance.event(
      LogEvents.uiRecoveryPhraseConfirmationObserved,
      fields: {'phase': LogValue.token('shown')},
    );
    AppLogger.instance.event(
      LogEvents.uiRecoveryPhraseConfirmationObserved,
      fields: {
        'phase': LogValue.token('phrase_received'),
        'wordCount': LogValue.count(phrase.length),
      },
    );

    final result = await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => RecoveryPhraseConfirmDialog(phrase: phrase),
    );

    AppLogger.instance.event(
      LogEvents.uiRecoveryPhraseConfirmationObserved,
      fields: {
        'phase': LogValue.token('closed'),
        if (result != null) 'confirmed': LogValue.flag(result),
      },
    );
    return result ?? false;
  }

  @override
  State<RecoveryPhraseConfirmDialog> createState() =>
      _RecoveryPhraseConfirmDialogState();
}

class _RecoveryPhraseConfirmDialogState
    extends State<RecoveryPhraseConfirmDialog> {
  late List<int> _hiddenIndices;
  late List<String?> _selectedWords;
  late List<String> _wordOptions;
  late Map<String, int> _wordCounts;
  final ShakeController _shake = ShakeController();

  @override
  void dispose() {
    _shake.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _initializeChallenge();
  }

  void _initializeChallenge() {
    final random = widget.random ?? Random();

    final indices = <int>{};
    while (indices.length < 3) {
      indices.add(random.nextInt(12));
    }
    _hiddenIndices = indices.toList()..sort();
    _selectedWords = List.filled(3, null);

    final correctWords = _hiddenIndices.map((i) => widget.phrase[i]).toList();
    final decoys = <String>{};
    while (decoys.length < 6) {
      final word =
          bip39EnglishWordlist[random.nextInt(bip39EnglishWordlist.length)];
      if (!correctWords.contains(word) && !decoys.contains(word)) {
        decoys.add(word);
      }
    }
    // Keep one chip per word, but retain every challenged occurrence.
    _wordCounts = {};
    for (final word in [...correctWords, ...decoys]) {
      _wordCounts.update(word, (count) => count + 1, ifAbsent: () => 1);
    }
    _wordOptions = _wordCounts.keys.toList()..shuffle(random);
  }

  bool get _allCorrect {
    for (var i = 0; i < 3; i++) {
      final expectedWord = widget.phrase[_hiddenIndices[i]];
      if (_selectedWords[i] != expectedWord) {
        return false;
      }
    }
    return true;
  }

  bool get _allFilled => _selectedWords.every((w) => w != null);

  void _selectWord(int slotIndex, String word) {
    setState(() {
      _selectedWords[slotIndex] = word;
    });
    if (_allFilled && !_allCorrect) _shake.shake();
  }

  void _clearSlot(int slotIndex) {
    setState(() {
      _selectedWords[slotIndex] = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return AppDialog(
      icon: AppIcons.checkCircleOutline,
      title: l10n.verifyBackup,
      maxWidth: 460,
      body: ShakeTransition(
        controller: _shake,
        duration: AppMotionFx.shakeRow,
        child: SizedBox(
          width: 400,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.verifyBackupDescription,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 14,
                    color: context.chroma.textSecondary,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: AppSpacing.l),
                ...List.generate(3, (i) {
                  final position = _hiddenIndices[i] + 1;
                  final selectedWord = _selectedWords[i];
                  final expected = widget.phrase[_hiddenIndices[i]];
                  final isCorrect = selectedWord == expected;

                  return Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.s + 4),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 80,
                          child: Text(
                            l10n.recoveryPhraseWordNumber(position),
                            style: TextStyle(
                              fontFamily: AppTypography.fontFamily,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: context.chroma.textSecondary,
                            ),
                          ),
                        ),
                        Expanded(
                          child: _WordSlot(
                            word: selectedWord,
                            allFilled: _allFilled,
                            isCorrect: isCorrect,
                            onClear: selectedWord != null
                                ? () => _clearSlot(i)
                                : null,
                          ),
                        ),
                      ],
                    ),
                  );
                }),
                const SizedBox(height: AppSpacing.s),
                Text(
                  l10n.selectCorrectWords,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: context.chroma.textTertiary,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                Wrap(
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.s,
                  children: _wordOptions.map((word) {
                    final isSelected =
                        _selectedWords
                            .where((selected) => selected == word)
                            .length >=
                        _wordCounts[word]!;
                    return _WordOption(
                      label: word,
                      selected: isSelected,
                      onTap: isSelected
                          ? null
                          : () {
                              final emptySlot = _selectedWords.indexOf(null);
                              if (emptySlot != -1) {
                                _selectWord(emptySlot, word);
                              }
                            },
                    );
                  }).toList(),
                ),
                if (_allFilled && !_allCorrect) ...[
                  const SizedBox(height: AppSpacing.l),
                  AppCallout(
                    tone: CalloutTone.error,
                    icon: AppIcons.warning,
                    message: l10n.wordsIncorrect,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        AppDialogButton(
          label: l10n.phraseConfirm,
          onPressed: _allFilled && _allCorrect
              ? () => Navigator.of(context).pop(true)
              : null,
        ),
      ],
    );
  }
}

class _WordSlot extends StatelessWidget {
  final String? word;
  final bool allFilled;
  final bool isCorrect;
  final VoidCallback? onClear;

  const _WordSlot({
    required this.word,
    required this.allFilled,
    required this.isCorrect,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    final filled = word != null;
    final showStatus = allFilled && filled;

    final bg = !filled
        ? context.chroma.surfaceRaised
        : showStatus
        ? (isCorrect
              ? context.chroma.accentContainer
              : context.chroma.danger.withValues(alpha: 0.14))
        : context.chroma.surfaceRaised;
    final border = !filled
        ? context.chroma.borderSubtle
        : showStatus
        ? (isCorrect ? context.chroma.accent : context.chroma.danger)
        : context.chroma.accentBorder;

    return Semantics(
      button: filled,
      enabled: filled,
      onTap: onClear,
      child: FocusableActionDetector(
        enabled: filled,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              onClear?.call();
              return null;
            },
          ),
        },
        child: MouseRegion(
          cursor: filled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          child: GestureDetector(
            excludeFromSemantics: true,
            onTap: onClear,
            behavior: HitTestBehavior.opaque,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.m,
                vertical: 10,
              ),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(AppRadius.s),
                border: Border.all(color: border, width: filled ? 1.5 : 1),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    word ??
                        AppLocalizations.of(context)!.recoveryPhraseTapToSelect,
                    style: TextStyle(
                      fontFamily: filled
                          ? 'JetBrainsMono'
                          : AppTypography.fontFamily,
                      fontSize: 13,
                      fontWeight: filled ? FontWeight.w600 : FontWeight.w400,
                      color: filled
                          ? context.chroma.textPrimary
                          : context.chroma.textDisabled,
                    ),
                  ),
                  if (filled)
                    Icon(
                      AppIcons.close,
                      size: 16,
                      color: context.chroma.textTertiary,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WordOption extends StatefulWidget {
  final String label;
  final bool selected;
  final VoidCallback? onTap;

  const _WordOption({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_WordOption> createState() => _WordOptionState();
}

class _WordOptionState extends State<_WordOption> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final disabled = widget.onTap == null;
    final fg = widget.selected
        ? context.chroma.textDisabled
        : (_hovered ? context.chroma.accent : context.chroma.textPrimary);
    final bg = widget.selected
        ? context.chroma.surface
        : (_hovered ? context.chroma.surfaceRaised : context.chroma.surface);
    final border = widget.selected
        ? context.chroma.borderSubtle
        : (_hovered
              ? context.chroma.accentBorder
              : context.chroma.borderSubtle);

    return Semantics(
      button: true,
      selected: widget.selected,
      enabled: !disabled,
      onTap: widget.onTap,
      child: FocusableActionDetector(
        enabled: !disabled,
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onTap?.call();
              return null;
            },
          ),
        },
        child: MouseRegion(
          onEnter: (_) {
            if (!disabled) setState(() => _hovered = true);
          },
          onExit: (_) => setState(() => _hovered = false),
          cursor: disabled
              ? SystemMouseCursors.basic
              : SystemMouseCursors.click,
          child: GestureDetector(
            excludeFromSemantics: true,
            onTap: widget.onTap,
            behavior: HitTestBehavior.opaque,
            child: Opacity(
              opacity: widget.selected ? 0.4 : 1.0,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: AppRadius.rPill,
                  border: Border.all(color: border),
                ),
                child: Text(
                  widget.label,
                  style: TextStyle(
                    fontFamily: 'JetBrainsMono',
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

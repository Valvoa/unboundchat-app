// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Widget for entering a 12-word recovery phrase with validation and autocomplete.
class RecoveryPhraseInput extends StatefulWidget {
  /// Current words (12 elements, empty strings for unfilled)
  final List<String> words;

  /// Validation status for each word (true = valid, false = invalid, null = not checked)
  final List<bool?> wordValidation;

  /// Called when a word changes
  final void Function(int index, String word) onWordChanged;

  /// Called when the user pastes a full phrase
  final void Function(String phrase) onPhrasePasted;

  /// Get autocomplete suggestions for a prefix
  final List<String> Function(String prefix) getSuggestions;

  const RecoveryPhraseInput({
    super.key,
    required this.words,
    required this.wordValidation,
    required this.onWordChanged,
    required this.onPhrasePasted,
    required this.getSuggestions,
  });

  @override
  State<RecoveryPhraseInput> createState() => _RecoveryPhraseInputState();
}

class _RecoveryPhraseInputState extends State<RecoveryPhraseInput> {
  final List<TextEditingController> _controllers = [];
  final List<FocusNode> _focusNodes = [];

  @override
  void initState() {
    super.initState();
    for (var i = 0; i < 12; i++) {
      _controllers.add(TextEditingController(text: widget.words[i]));
      _focusNodes.add(FocusNode());
    }
  }

  @override
  void didUpdateWidget(RecoveryPhraseInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Update controllers if words changed externally (e.g., from paste)
    for (var i = 0; i < 12; i++) {
      if (_controllers[i].text != widget.words[i]) {
        _controllers[i].text = widget.words[i];
      }
    }
  }

  @override
  void dispose() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    for (final focusNode in _focusNodes) {
      focusNode.dispose();
    }
    super.dispose();
  }

  void _handlePaste(int index) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text == null) return;

    final text = data!.text!.trim();

    // Match the separators accepted by RecoveryPhraseService.parsePhrase.
    if (RegExp(r'[,\s]').hasMatch(text)) {
      widget.onPhrasePasted(text);
    } else {
      // Single word paste
      widget.onWordChanged(index, text);
    }
  }

  void _moveToNextField(int currentIndex) {
    if (currentIndex < 11) {
      _focusNodes[currentIndex + 1].requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Paste button
        Align(
          alignment: AlignmentDirectional.centerEnd,
          child: TextButton.icon(
            onPressed: () => _handlePaste(0),
            icon: const Icon(AppIcons.paste, size: 18),
            label: Text(AppLocalizations.of(context)!.pastePhrase),
          ),
        ),

        const SizedBox(height: 8),

        // Two broad columns keep long BIP39 words readable on phones.
        GridView.builder(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisExtent: 48,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
          ),
          itemCount: 12,
          itemBuilder: (context, index) {
            return _WordInputField(
              index: index,
              controller: _controllers[index],
              focusNode: _focusNodes[index],
              isValid: widget.wordValidation[index],
              onChanged: (word) => widget.onWordChanged(index, word),
              onSubmitted: () => _moveToNextField(index),
              getSuggestions: widget.getSuggestions,
            );
          },
        ),
      ],
    );
  }
}

/// Single word input field with autocomplete
class _WordInputField extends StatelessWidget {
  final int index;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool? isValid;
  final void Function(String) onChanged;
  final VoidCallback onSubmitted;
  final List<String> Function(String prefix) getSuggestions;

  const _WordInputField({
    required this.index,
    required this.controller,
    required this.focusNode,
    required this.isValid,
    required this.onChanged,
    required this.onSubmitted,
    required this.getSuggestions,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;

    // Determine border and icon based on validation
    Color? borderColor;
    Widget? suffixIcon;

    if (isValid == true) {
      borderColor = c.success.withValues(alpha: .55);
      suffixIcon = Icon(AppIcons.checkCircle, color: c.success, size: 18);
    } else if (isValid == false) {
      borderColor = c.danger;
      suffixIcon = Icon(AppIcons.error, color: c.danger, size: 18);
    }

    return Autocomplete<String>(
      focusNode: focusNode,
      textEditingController: controller,
      optionsBuilder: (textEditingValue) {
        if (textEditingValue.text.isEmpty) {
          return const Iterable<String>.empty();
        }
        return getSuggestions(textEditingValue.text);
      },
      onSelected: (String selection) {
        controller.text = selection;
        onChanged(selection);
        onSubmitted();
      },
      fieldViewBuilder:
          (context, textController, fieldFocusNode, onFieldSubmitted) {
            return TextField(
              controller: textController,
              focusNode: fieldFocusNode,
              decoration: InputDecoration(
                prefixIcon: SizedBox(
                  width: 28,
                  child: Center(
                    child: Text(
                      '${index + 1}',
                      style: AppTypography.metaMono.copyWith(
                        color: c.textDisabled,
                      ),
                    ),
                  ),
                ),
                prefixIconConstraints: const BoxConstraints(minWidth: 28),
                suffixIcon: suffixIcon,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.button),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.button),
                  borderSide: BorderSide(
                    color: borderColor ?? c.borderSubtle,
                    width: borderColor != null ? 2 : 1,
                  ),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.button),
                  borderSide: BorderSide(
                    color: borderColor ?? c.accent,
                    width: 2,
                  ),
                ),
                isDense: true,
              ),
              style: AppTypography.mono.copyWith(color: c.textPrimary),
              textInputAction: index < 11
                  ? TextInputAction.next
                  : TextInputAction.done,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (value) {
                onChanged(value);
              },
              onSubmitted: (_) {
                onFieldSubmitted();
                onSubmitted();
              },
            );
          },
      optionsViewBuilder: (context, onSelected, options) {
        return Align(
          alignment: AlignmentDirectional.topStart,
          child: Material(
            elevation: 4,
            borderRadius: BorderRadius.circular(8),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200, maxWidth: 200),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: options.length,
                itemBuilder: (context, index) {
                  final option = options.elementAt(index);
                  return ListTile(
                    dense: true,
                    title: Text(
                      option,
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                    onTap: () => onSelected(option),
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

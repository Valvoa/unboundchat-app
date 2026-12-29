// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../hermes/hermes_command_catalog.dart';

/// Minimum interactive height for one suggestion row.
const double hermesCommandSuggestionMinHeight = 44;

/// Share of the available height the inline suggestion panel may occupy.
const double hermesCommandAutocompleteHeightFraction = 0.4;

/// Tracks which catalog commands a Hermes composer draft is asking for.
///
/// It listens to the composer's own [TextEditingController] and [FocusNode] so
/// only the suggestion panel rebuilds per keystroke; the composer never has to
/// call `setState` for the popup.
final class HermesCommandAutocompleteController extends ChangeNotifier {
  HermesCommandAutocompleteController({
    required TextEditingController text,
    required FocusNode focusNode,
    required bool Function() isEnabled,
  }) : _text = text,
       _focusNode = focusNode,
       _isEnabled = isEnabled {
    _text.addListener(_refresh);
    _focusNode.addListener(_refresh);
    _rawMatches = _computeMatches();
  }

  final TextEditingController _text;
  final FocusNode _focusNode;
  final bool Function() _isEnabled;

  List<HermesCommandSpec> _rawMatches = const [];
  int _highlightIndex = -1;

  /// Draft value the user explicitly dismissed the panel for.
  String? _dismissedDraft;

  /// Commands offered for the current draft, in catalog order.
  ///
  /// The composer gate is read lazily rather than pushed in, so a media draft
  /// appearing during a build never notifies listeners mid-frame.
  List<HermesCommandSpec> get matches =>
      _isEnabled() ? _rawMatches : const <HermesCommandSpec>[];

  bool get isOpen => matches.isNotEmpty;

  /// Index into [matches], or -1 when the user has not moved the highlight.
  int get highlightIndex =>
      _highlightIndex < matches.length ? _highlightIndex : -1;

  HermesCommandSpec? get highlighted =>
      highlightIndex < 0 ? null : matches[highlightIndex];

  List<HermesCommandSpec> _computeMatches() {
    if (!_focusNode.hasFocus) return const [];
    final draft = _text.text;
    if (_dismissedDraft == draft) return const [];
    return hermesCommandMatches(draft);
  }

  void _refresh() {
    if (_dismissedDraft != null && _dismissedDraft != _text.text) {
      _dismissedDraft = null;
    }
    final next = _computeMatches();
    if (_sameMatches(next, _rawMatches)) return;
    _rawMatches = next;
    _highlightIndex = -1;
    notifyListeners();
  }

  static bool _sameMatches(
    List<HermesCommandSpec> a,
    List<HermesCommandSpec> b,
  ) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (!identical(a[index], b[index])) return false;
    }
    return true;
  }

  /// Moves the keyboard highlight by [delta], wrapping at both ends.
  void moveHighlight(int delta) {
    final count = matches.length;
    if (count == 0) return;
    final next = _highlightIndex < 0
        ? (delta > 0 ? 0 : count - 1)
        : (_highlightIndex + delta) % count;
    _highlightIndex = next < 0 ? next + count : next;
    notifyListeners();
  }

  /// Closes the panel until the draft changes again.
  void dismiss() {
    if (_rawMatches.isEmpty && _dismissedDraft == _text.text) return;
    _dismissedDraft = _text.text;
    _rawMatches = const [];
    _highlightIndex = -1;
    notifyListeners();
  }

  @override
  void dispose() {
    _text.removeListener(_refresh);
    _focusNode.removeListener(_refresh);
    super.dispose();
  }
}

/// Intercepts composer key events the open suggestion panel owns.
///
/// It sits above the text field so it sees Enter, Tab, Escape and the arrows
/// before the default text-editing shortcuts do, and only claims them while
/// the panel is open.
class HermesCommandAutocompleteKeys extends StatelessWidget {
  const HermesCommandAutocompleteKeys({
    super.key,
    required this.controller,
    required this.onSelected,
    required this.child,
  });

  final HermesCommandAutocompleteController controller;
  final ValueChanged<HermesCommandSpec> onSelected;
  final Widget child;

  KeyEventResult _handle(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (!controller.isOpen) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        controller.moveHighlight(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        controller.moveHighlight(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.escape:
        controller.dismiss();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.tab:
        final highlighted = controller.highlighted;
        if (highlighted == null) return KeyEventResult.ignored;
        onSelected(highlighted);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: _handle,
    child: child,
  );
}

/// Inline command suggestions rendered directly above the Hermes composer.
///
/// An inline panel is used instead of an `Overlay`/`OverlayPortal`: the Hermes
/// composer already owns a reverse [SingleChildScrollView] whose height the
/// keyboard drives, so a sibling panel inherits the keyboard inset, the safe
/// area and the composer's own paint order for free.
class HermesCommandAutocomplete extends StatelessWidget {
  const HermesCommandAutocomplete({
    super.key,
    required this.controller,
    required this.onSelected,
  });

  final HermesCommandAutocompleteController controller;
  final ValueChanged<HermesCommandSpec> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final matches = controller.matches;
        if (matches.isEmpty) return const SizedBox.shrink();
        final highlightIndex = controller.highlightIndex;
        // Part of the text field's tap region: the composer unfocuses on a
        // tap outside, which would close this panel on pointer down and
        // swallow the tap before it reaches a row.
        return TextFieldTapRegion(
          child: Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.s),
            child: Semantics(
              container: true,
              label: l10n.hermesCommands,
              child: Container(
                key: const ValueKey('hermes-command-autocomplete'),
                constraints: BoxConstraints(
                  maxHeight:
                      MediaQuery.sizeOf(context).height *
                      hermesCommandAutocompleteHeightFraction,
                ),
                // The catalog is small and bounded, so every row is built: a
                // lazy viewport would hide later commands from screen readers
                // and from find-by-key navigation.
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(start: 12),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (var index = 0; index < matches.length; index++)
                          _HermesCommandSuggestion(
                            command: matches[index],
                            highlighted: index == highlightIndex,
                            onSelected: () => onSelected(matches[index]),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _HermesCommandSuggestion extends StatelessWidget {
  const _HermesCommandSuggestion({
    required this.command,
    required this.highlighted,
    required this.onSelected,
  });

  final HermesCommandSpec command;
  final bool highlighted;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final description = command.descriptionOf(l10n);
    final argsHint = command.argsHint;
    final signature = argsHint == null
        ? command.literal
        : '${command.literal} $argsHint';
    return Semantics(
      button: true,
      label: '${command.literal}, $description',
      child: ExcludeSemantics(
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: ValueKey('hermes-command-suggestion-${command.name}'),
            onTap: onSelected,
            customBorder: const StadiumBorder(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: hermesCommandSuggestionMinHeight,
              ),
              child: Align(
                widthFactor: 1,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: highlighted
                        ? context.chroma.accentContainer
                        : context.chroma.surfaceRaised,
                    border: Border.all(
                      color: highlighted
                          ? context.chroma.accentBorder
                          : context.chroma.borderSubtle,
                    ),
                    borderRadius: AppRadius.rPill,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    child: Text(
                      signature,
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.mono.copyWith(
                        color: context.chroma.accentInk,
                      ),
                    ),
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

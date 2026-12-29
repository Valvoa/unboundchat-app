// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../l10n/app_localizations.dart';
import 'runtime_composer_intent.dart';

/// Minimum interactive height for one suggestion row.
const double runtimeComposerSuggestionMinHeight = 44;

/// Share of the available height the suggestion panel may occupy.
const double runtimeComposerAutocompleteHeightFraction = 0.4;

/// Upper bound on rows, so a large skills library stays a short, scannable
/// list; typing more of the name narrows it.
const int runtimeComposerSuggestionLimit = 40;

/// One slash suggestion: a built-in command or an installed skill.
class RuntimeComposerSuggestion {
  /// A built-in command such as `/learn`.
  const RuntimeComposerSuggestion.builtin(RuntimeComposerBuiltin this.builtin)
    : skill = null;

  /// An installed skill offered as `/skill-name`.
  const RuntimeComposerSuggestion.skill(RuntimeComposerSkill this.skill)
    : builtin = null;

  /// The built-in command, when this is one.
  final RuntimeComposerBuiltin? builtin;

  /// The skill, when this is one.
  final RuntimeComposerSkill? skill;

  /// The command or skill name without its slash.
  String get name => builtin?.name ?? skill!.name;

  /// The typed form, e.g. `/deep-research`. Never localized.
  String get literal => '/$name';

  /// Localized description for built-ins; a skill's own description.
  String descriptionOf(AppLocalizations l10n) => switch (builtin) {
    RuntimeComposerBuiltin.deepResearch =>
      l10n.runtimeComposerDeepResearchDescription,
    RuntimeComposerBuiltin.learn => l10n.runtimeComposerLearnDescription,
    RuntimeComposerBuiltin.refine => l10n.runtimeComposerRefineDescription,
    RuntimeComposerBuiltin.personality =>
      l10n.runtimeComposerPersonalityDescription,
    null => skill!.description,
  };
}

/// Matches a draft that is nothing but a partially typed command.
final _draftPattern = RegExp(r'^/[a-z0-9_-]*$', caseSensitive: false);

/// Built-ins first, then skills, whose names start with the draft's prefix.
///
/// Empty unless the WHOLE draft is a bare command prefix, so a slash inside
/// ordinary prose never opens the panel.
List<RuntimeComposerSuggestion> runtimeComposerSuggestions(
  String draft,
  List<RuntimeComposerSkill> skills,
) {
  if (!_draftPattern.hasMatch(draft)) return const [];
  final prefix = draft.substring(1).toLowerCase();
  return [
    for (final builtin in RuntimeComposerBuiltin.values)
      if (builtin.name.startsWith(prefix))
        RuntimeComposerSuggestion.builtin(builtin),
    for (final skill in skills)
      if (skill.name.startsWith(prefix) &&
          RuntimeComposerBuiltin.byName(skill.name) == null)
        RuntimeComposerSuggestion.skill(skill),
  ].take(runtimeComposerSuggestionLimit).toList(growable: false);
}

/// Tracks which commands and skills the v2 composer draft is asking for.
///
/// It listens to the composer's own [TextEditingController] and [FocusNode],
/// so only the suggestion panel rebuilds per keystroke.
final class RuntimeComposerAutocompleteController extends ChangeNotifier {
  /// Creates a controller over the composer's text and focus.
  RuntimeComposerAutocompleteController({
    required TextEditingController text,
    required FocusNode focusNode,
    required bool Function() isEnabled,
    required List<RuntimeComposerSkill> Function() skills,
  }) : _text = text,
       _focusNode = focusNode,
       _isEnabled = isEnabled,
       _skills = skills {
    _text.addListener(refresh);
    _focusNode.addListener(refresh);
    _rawMatches = _computeMatches();
  }

  final TextEditingController _text;
  final FocusNode _focusNode;
  final bool Function() _isEnabled;
  final List<RuntimeComposerSkill> Function() _skills;

  List<RuntimeComposerSuggestion> _rawMatches = const [];
  int _highlightIndex = -1;

  /// Draft the user explicitly dismissed the panel for.
  String? _dismissedDraft;

  /// Suggestions for the current draft. The composer gate is read lazily, so
  /// a gate change during a build never notifies listeners mid-frame.
  List<RuntimeComposerSuggestion> get matches =>
      _isEnabled() ? _rawMatches : const <RuntimeComposerSuggestion>[];

  /// Whether the panel is showing.
  bool get isOpen => matches.isNotEmpty;

  /// Index into [matches], or -1 when the user has not moved the highlight.
  int get highlightIndex =>
      _highlightIndex < matches.length ? _highlightIndex : -1;

  /// The keyboard-highlighted suggestion, if any.
  RuntimeComposerSuggestion? get highlighted =>
      highlightIndex < 0 ? null : matches[highlightIndex];

  List<RuntimeComposerSuggestion> _computeMatches() {
    if (!_focusNode.hasFocus) return const [];
    final draft = _text.text;
    if (_dismissedDraft == draft) return const [];
    return runtimeComposerSuggestions(draft, _skills());
  }

  /// Recomputes suggestions, e.g. after the skills library changed.
  void refresh() {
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
    List<RuntimeComposerSuggestion> a,
    List<RuntimeComposerSuggestion> b,
  ) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index].name != b[index].name || a[index].skill != b[index].skill) {
        return false;
      }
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
    _text.removeListener(refresh);
    _focusNode.removeListener(refresh);
    super.dispose();
  }
}

/// Handles the keys the open suggestion panel owns (arrows, Enter, Tab,
/// Escape). The composer calls this from its text field's own key handler,
/// before its Enter-to-send shortcut, so a highlighted suggestion wins.
KeyEventResult handleRuntimeComposerSuggestionKey(
  RuntimeComposerAutocompleteController controller,
  KeyEvent event,
  ValueChanged<RuntimeComposerSuggestion> onSelected,
) {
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

/// Inline slash suggestions rendered directly above the composer card.
///
/// Same inline-panel choice as the Hermes composer: a sibling above the card
/// inherits the keyboard inset, safe area and paint order without an overlay.
class RuntimeComposerAutocomplete extends StatelessWidget {
  /// Creates the panel for [controller].
  const RuntimeComposerAutocomplete({
    super.key,
    required this.controller,
    required this.onSelected,
  });

  /// The suggestion state to render.
  final RuntimeComposerAutocompleteController controller;

  /// Called when a row is tapped.
  final ValueChanged<RuntimeComposerSuggestion> onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final matches = controller.matches;
        if (matches.isEmpty) return const SizedBox.shrink();
        final highlightIndex = controller.highlightIndex;
        // Part of the text field's tap region: tapping a row must not first
        // unfocus the composer, which would close the panel on pointer down.
        return TextFieldTapRegion(
          child: Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.s),
            child: Semantics(
              container: true,
              label: l10n.runtimeComposerCommandsLabel,
              child: Container(
                key: const ValueKey('runtime-composer-autocomplete'),
                constraints: BoxConstraints(
                  maxHeight:
                      MediaQuery.sizeOf(context).height *
                      runtimeComposerAutocompleteHeightFraction,
                ),
                decoration: BoxDecoration(
                  color: context.chroma.surface,
                  borderRadius: AppRadius.rL,
                  border: Border.all(color: context.chroma.borderStrong),
                ),
                clipBehavior: Clip.antiAlias,
                // Bounded by [runtimeComposerSuggestionLimit], so every row is
                // built and stays reachable for screen readers.
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var index = 0; index < matches.length; index++)
                        _RuntimeComposerSuggestionRow(
                          suggestion: matches[index],
                          highlighted: index == highlightIndex,
                          onSelected: () => onSelected(matches[index]),
                        ),
                    ],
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

class _RuntimeComposerSuggestionRow extends StatelessWidget {
  const _RuntimeComposerSuggestionRow({
    required this.suggestion,
    required this.highlighted,
    required this.onSelected,
  });

  final RuntimeComposerSuggestion suggestion;
  final bool highlighted;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final description = suggestion.descriptionOf(l10n);
    final argsHint = suggestion.builtin?.argsHint;
    final signature = argsHint == null
        ? suggestion.literal
        : '${suggestion.literal} $argsHint';
    return Semantics(
      button: true,
      onTap: onSelected,
      selected: highlighted,
      label: description.isEmpty
          ? suggestion.literal
          : '${suggestion.literal}, $description',
      child: ExcludeSemantics(
        child: Material(
          color: highlighted
              ? context.chroma.accentContainer
              : Colors.transparent,
          child: InkWell(
            key: ValueKey('runtime-composer-suggestion-${suggestion.name}'),
            onTap: onSelected,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: runtimeComposerSuggestionMinHeight,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.m,
                  vertical: AppSpacing.s,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      signature,
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.mono.copyWith(
                        color: context.chroma.accentInk,
                      ),
                    ),
                    if (description.isNotEmpty)
                      Text(
                        description,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: context.chroma.textSecondary,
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

// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'hermes_prompt_card_footer.dart';
import 'hermes_prompt_labels.dart';
export 'hermes_prompt_labels.dart';

import '../../../../core/async/bounded.dart';

import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/permission_request_card.dart';
import '../../../../shared/widgets/workbench_surface.dart';
import '../../../hermes/hermes_interactive_messenger.dart';
import '../../../hermes/hermes_prompt.dart';
import '../../../hermes/hermes_conversation_address.dart';
import '../../../hermes/hermes_messenger.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';

typedef HermesPromptAnswerCallback =
    Future<HermesPromptAnswerActionResult> Function(
      int promptLocalMessageId,
      String optionId,
    );

/// Asks the chat surface to focus its composer, optionally prefilled.
typedef HermesPromptOtherCallback = void Function(String? prefill);

/// Asks the chat surface to send [text] now; `false` means it no longer owns
/// the interaction, so the card must fall back to prefilling the composer.
typedef HermesPromptSendTextCallback = Future<bool> Function(String text);

final RegExp _hermesPromptDigitsOnly = RegExp(r'^[0-9]+$');

/// The `other` escape id stock appends to every clarify prompt.
const String _hermesPromptOtherOptionId = 'other';

/// Composes the answer text stock Hermes accepts for a multi-select clarify.
///
/// Why two forms: stock parses a free-text clarify reply in
/// `tools/clarify_gateway.py::_coerce_multi_select_text`, which accepts either
/// the exact registered choice labels or 1-based positions. Labels are the
/// readable form, but they must be abandoned whenever
/// (a) a label contains a `,` — the token separator stock splits on
///     (`clarify_gateway.py:394-400`), so the label would break into garbage
///     tokens and stock would reject the whole reply;
/// (b) a label is at least [hermesMaximumPromptOptionLabelCharacters] runes
///     long — the relay adapter truncates with `str(choice)[:75]`
///     (`gateway/relay/adapter.py:3024`), so what we display is very likely
///     not the string stock compares against; or
/// (c) a label is, after trimming, all digits — stock would read it as a
///     position rather than as a label.
String hermesPromptMultiSelectAnswerText(
  List<HermesPromptOption> selectable,
  Set<String> checkedIds,
) {
  final labels = <String>[];
  final positions = <String>[];
  var needsPositions = false;
  for (var index = 0; index < selectable.length; index++) {
    final option = selectable[index];
    if (!checkedIds.contains(option.id)) continue;
    labels.add(option.label);
    positions.add('${index + 1}');
    if (option.label.contains(',') ||
        option.label.runes.length >= hermesMaximumPromptOptionLabelCharacters ||
        _hermesPromptDigitsOnly.hasMatch(option.label.trim())) {
      needsPositions = true;
    }
  }
  return (needsPositions ? positions : labels).join(', ');
}

/// One card submission: the option id to answer with, and the follow-up text
/// to post once that answer comes back confirmed (`null` when there is none).
final class HermesPromptComposedAnswer {
  const HermesPromptComposedAnswer({required this.optionId, this.text});

  final String optionId;
  final String? text;

  @override
  bool operator ==(Object other) =>
      other is HermesPromptComposedAnswer &&
      optionId == other.optionId &&
      text == other.text;

  @override
  int get hashCode => Object.hash(optionId, text);

  @override
  String toString() => 'HermesPromptComposedAnswer($optionId, $text)';
}

/// Composes what one card sends for [checkedIds] plus the user's own [ownText].
///
/// Returns `null` when the user has neither ticked a box nor written anything.
///
/// Why the mixed form differs from [hermesPromptMultiSelectAnswerText]: a
/// ticks-only reply is still a *selection*, so stock is meant to parse it and
/// positions are a legitimate fallback. A reply that also carries the user's
/// own answer must do the opposite — it has to survive
/// `clarify_gateway.py::_coerce_multi_select_text` *unparsed* so the verbatim
/// text reaches the agent:
///
/// - stock splits the reply on commas and rejects the whole reply at the first
///   token that is neither a 1-based position nor an exact label
///   (`clarify_gateway.py:394-425`). The own answer is sent as **one more item
///   of the same comma list** — "A, C, my idea" — so the agent reads it as an
///   answer of equal standing, not as a remark glued onto the last option
///   (the first phone test of the glued form had the agent report
///   "C — my idea" as a single option). Coercion still returns `None` because
///   the own answer is not a label;
/// - the one case where it *would* coerce is an own answer made only of
///   tokens stock understands (a bare number, or text equal to a label): stock
///   would then silently turn "2" into option 2. Only then the own answer is
///   glued onto the last label with space–em-dash–space, which can never
///   equal a label;
/// - once `other` has been answered the entry is in `awaiting_text` mode
///   (`mark_awaiting_text`, `clarify_gateway.py:466-476`) and a reply that
///   fails coercion is handed to the agent verbatim instead of being
///   classified as prose and cancelling the clarify
///   (`clarify_gateway.py:341-343`). That is why the caller may only send this
///   text *after* the `other` answer came back submitted;
/// - the labels are therefore prose the agent reads, never machine tokens, so
///   positions are never used here, and the `(Recommended)` decoration is
///   dropped: on this path nothing strips it, and it is not part of what the
///   user chose.
HermesPromptComposedAnswer? hermesPromptComposedAnswer(
  List<HermesPromptOption> selectable,
  Set<String> checkedIds,
  String ownText,
) {
  final own = ownText.trim();
  final chosen = selectable
      .where((option) => checkedIds.contains(option.id))
      .toList(growable: false);
  if (own.isEmpty) {
    if (chosen.isEmpty) return null;
    if (chosen.length == 1) {
      // One checked box is an ordinary single answer. Routing it through
      // `other` plus a text message would race the structured answer stock
      // already understands, for no added expressiveness.
      return HermesPromptComposedAnswer(optionId: chosen.single.id);
    }
    return HermesPromptComposedAnswer(
      optionId: _hermesPromptOtherOptionId,
      text: hermesPromptMultiSelectAnswerText(selectable, checkedIds),
    );
  }
  if (chosen.isEmpty) {
    final named = hermesPromptOptionNamedByOwnAnswer(selectable, own);
    if (named != null) return HermesPromptComposedAnswer(optionId: named.id);
    return HermesPromptComposedAnswer(
      optionId: _hermesPromptOtherOptionId,
      text: own,
    );
  }
  final labels = chosen
      .map((option) => hermesPromptLabelWithoutRecommended(option.label))
      .join(', ');
  final separator = _ownAnswerWouldCoerce(selectable, own) ? ' — ' : ', ';
  return HermesPromptComposedAnswer(
    optionId: _hermesPromptOtherOptionId,
    text: '$labels$separator$own',
  );
}

/// Whether stock would parse [own] as a selection instead of reading it.
///
/// True when every comma-separated token is a bare number or an option label
/// (compared the way stock does: trimmed, case-insensitive, decoration
/// stripped).
bool _ownAnswerWouldCoerce(List<HermesPromptOption> selectable, String own) {
  final labels = {
    for (final option in selectable)
      hermesPromptLabelWithoutRecommended(option.label).toLowerCase(),
  };
  final tokens = own.split(',').map((token) => token.trim());
  return tokens.every(
    (token) =>
        token.isEmpty ||
        RegExp(r'^\d+$').hasMatch(token) ||
        labels.contains(
          hermesPromptLabelWithoutRecommended(token).toLowerCase(),
        ),
  );
}

/// An authenticated relay prompt rendered inside its transcript message.
class HermesPromptCard extends StatefulWidget {
  const HermesPromptCard({
    super.key,
    required this.promptLocalMessageId,
    required this.prompt,
    required this.promptOwner,
    this.conversationAddress,
    this.onAnswer,
    this.onOtherSubmitted,
    this.onSendSelectionText,
    this.body,
  });

  final int promptLocalMessageId;
  final HermesPrompt prompt;
  final Object promptOwner;

  /// Captured route supplied by the conversation host, never inferred from text.
  final HermesConversationAddress? conversationAddress;
  final HermesPromptAnswerCallback? onAnswer;
  final HermesPromptOtherCallback? onOtherSubmitted;
  final HermesPromptSendTextCallback? onSendSelectionText;
  final Widget? body;

  @override
  State<HermesPromptCard> createState() => _HermesPromptCardState();
}

class _HermesPromptCardState extends State<HermesPromptCard> {
  HermesPromptAnswerActionResult? _localResult;
  String? _acceptedAnswerId;
  bool _submitting = false;
  bool _lateDraftSending = false;
  bool _lateDraftSent = false;
  bool _lateDraftFailed = false;
  bool _followUpSending = false;
  bool _followUpSent = false;
  bool _followUpFailed = false;
  String? _sentOptionId;
  String? _sentSelectionText;
  VoidCallback? _continueFollowUp;
  Future<HermesPromptAnswerActionResult>? _inFlightAnswer;
  bool _waitingForReadiness = false;
  Completer<bool>? _readinessFinished;
  final Set<String> _checkedOptionIds = <String>{};
  final TextEditingController _ownAnswerController = TextEditingController();

  @override
  void initState() {
    super.initState();
    // Send's enablement depends on the field, so every keystroke must rebuild.
    _ownAnswerController.addListener(_onOwnAnswerChanged);
    _recordDenial();
    _recordMode();
  }

  void _recordMode() {
    if (widget.prompt.kind != HermesPromptKind.clarify) return;
    AppLogger.instance.event(
      LogEvents.chatHermesPromptModeObserved,
      fields: {
        'prompt': LogValue.ref(
          LogRef.opaque(
            widget.prompt.promptId.replaceAll('.', ''),
            minLength: 14,
          ),
        ),
        'mode': LogValue.token(
          widget.prompt.multiSelect == null
              ? 'stock_relay'
              : widget.prompt.multiSelect!
              ? 'native_multi'
              : 'native_single',
        ),
      },
    );
  }

  void _recordDenial() {
    if (!_denied) return;
    AppLogger.instance.event(
      LogEvents.chatHermesPromptAnswerOk,
      fields: {
        'reason': LogValue.token('denied'),
        'prompt': LogValue.ref(
          LogRef.opaque(
            widget.prompt.promptId.replaceAll('.', ''),
            minLength: 14,
          ),
        ),
      },
    );
  }

  @override
  void dispose() {
    _finishReadinessWait();
    _ownAnswerController
      ..removeListener(_onOwnAnswerChanged)
      ..dispose();
    super.dispose();
  }

  void _onOwnAnswerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant HermesPromptCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_answerMayBePending ||
        (_waitingForReadiness && widget.prompt.pendingAnswer != null)) {
      _finishReadinessWait();
      _submitting = false;
    }
    if (oldWidget.prompt.multiSelect != widget.prompt.multiSelect ||
        oldWidget.prompt.promptId != widget.prompt.promptId) {
      _recordMode();
    }
    if (widget.prompt.multiSelect != null &&
        oldWidget.prompt.state != widget.prompt.state &&
        const {
          HermesPromptState.acknowledged,
          HermesPromptState.responseWindowClosed,
          HermesPromptState.outdated,
          HermesPromptState.outcomeUnknown,
        }.contains(widget.prompt.state)) {
      final unavailable = const {
        HermesPromptState.outdated,
        HermesPromptState.responseWindowClosed,
        HermesPromptState.outcomeUnknown,
      }.contains(widget.prompt.state);
      AppLogger.instance.event(
        unavailable
            ? LogEvents.chatHermesPromptAnswerDegraded
            : LogEvents.chatHermesPromptAnswerOk,
        fields: {
          'prompt': LogValue.ref(
            LogRef.opaque(
              widget.prompt.promptId.replaceAll('.', ''),
              minLength: 14,
            ),
          ),
          'reason': LogValue.token(switch (widget.prompt.state) {
            HermesPromptState.acknowledged => 'native_settlement_acknowledged',
            HermesPromptState.responseWindowClosed =>
              'native_settlement_response_window_closed',
            HermesPromptState.outdated => 'native_settlement_outdated',
            HermesPromptState.outcomeUnknown =>
              'native_settlement_outcome_unknown',
            _ => 'native_settlement_other',
          }),
          if (unavailable) ...{
            'errorRuntimeType': LogValue.errorType(
              StateError('request_unavailable'),
            ),
            'errorCode': LogValue.errorCode(AppErrorCode.hermesSendRefused),
          },
        },
      );
    }
    if (oldWidget.prompt.state != widget.prompt.state ||
        oldWidget.prompt.selectedOptionId != widget.prompt.selectedOptionId) {
      _recordDenial();
    }
    if (oldWidget.conversationAddress != widget.conversationAddress ||
        oldWidget.prompt.promptVersion != widget.prompt.promptVersion ||
        oldWidget.prompt.promptId != widget.prompt.promptId ||
        oldWidget.promptLocalMessageId != widget.promptLocalMessageId ||
        !identical(oldWidget.promptOwner, widget.promptOwner)) {
      _finishReadinessWait();
      _localResult = null;
      _acceptedAnswerId = null;
      _submitting = false;
      _inFlightAnswer = null;
      _waitingForReadiness = false;
      _sentOptionId = null;
      _sentSelectionText = null;
      _continueFollowUp = null;
      _lateDraftSending = false;
      _lateDraftSent = false;
      _lateDraftFailed = false;
      _followUpSending = false;
      _followUpSent = false;
      _followUpFailed = false;
      _checkedOptionIds.clear();
      // Clearing notifies; the listener's setState is pointless mid-update.
      _ownAnswerController
        ..removeListener(_onOwnAnswerChanged)
        ..clear()
        ..addListener(_onOwnAnswerChanged);
    } else if (oldWidget.prompt.pendingAnswer != null &&
        widget.prompt.pendingAnswer == null &&
        (widget.prompt.state == HermesPromptState.submitted ||
            widget.prompt.state == HermesPromptState.acknowledged)) {
      // Persistence removes an answer only after matching its acceptance.
      // Retain that identity if settlement beats the callback's return.
      _acceptedAnswerId = oldWidget.prompt.pendingAnswer!.answerId;
      if (_localResult?.answerId == _acceptedAnswerId) {
        final continueFollowUp = _continueFollowUp;
        // Composer callbacks may rebuild ancestors; wait until this update
        // has painted, then recheck the captured ownership before sending.
        if (continueFollowUp != null) {
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => continueFollowUp(),
          );
        }
        _localResult = null;
      }
    }
  }

  bool get _denied =>
      widget.prompt.kind == HermesPromptKind.approval &&
      const {
        HermesPromptState.acknowledged,
        HermesPromptState.responseWindowClosed,
      }.contains(widget.prompt.state) &&
      const {'deny', 'cancel'}.contains(widget.prompt.selectedOptionId);

  bool get _answerNotStarted =>
      (_localResult?.state ==
              HermesPromptAnswerActionState.preparationNotStarted ||
          _localResult?.state == HermesPromptAnswerActionState.notAttempted) &&
      _localResult?.answerId == null;

  bool get _canAnswer =>
      !_nativeClosed &&
      !_submitting &&
      (widget.prompt.kind != HermesPromptKind.approval ||
          _sentOptionId == null) &&
      (_localResult == null || _answerNotStarted) &&
      widget.onAnswer != null &&
      widget.prompt.state == HermesPromptState.open &&
      widget.prompt.selectedOptionId == null &&
      widget.prompt.ownerEvidence == HermesPromptOwnerEvidence.matching &&
      widget.prompt.pendingAnswer == null;

  /// Options the user can pick; clarify always ends with the `other` escape.
  List<HermesPromptOption> get _selectableOptions => widget.prompt.options
      .where((option) => option.id != _hermesPromptOtherOptionId)
      .toList(growable: false);

  /// The `other` escape, rendered as its own one-tap button.
  List<HermesPromptOption> get _otherOptions => widget.prompt.options
      .where((option) => option.id == _hermesPromptOtherOptionId)
      .toList(growable: false);

  /// Whether this card answers with an inline own-answer field.
  ///
  /// Native text stays bound to this request. Stock relay Other retains its
  /// ordinary-message follow-up after confirmed queue admission.
  bool get _ownAnswerAnswering =>
      widget.prompt.kind == HermesPromptKind.clarify &&
      _otherOptions.isNotEmpty;

  String get _ownAnswerText => _ownAnswerController.text.trim();

  /// Only native clarify explicitly marked multiSelect uses tick boxes and Send.
  /// Native single-select and stock relay questions answer an option on one tap,
  /// using the approval card's shared buttons. Relay has no multi-select flag.
  /// Rows retain the checked choices through submission and settlement.
  bool get _checkboxAnswering =>
      widget.prompt.kind == HermesPromptKind.clarify &&
      widget.prompt.multiSelect == true &&
      _selectableOptions.isNotEmpty;

  void _toggleChecked(String optionId, bool checked) {
    if (!_canAnswer) return;
    setState(() {
      if (checked) {
        _checkedOptionIds.add(optionId);
      } else {
        _checkedOptionIds.remove(optionId);
      }
    });
  }

  /// Whether there is anything at all to submit right now.
  bool get _hasAnswerToSend =>
      _checkedOptionIds.isNotEmpty ||
      (_ownAnswerAnswering && _ownAnswerText.isNotEmpty);

  // Relay closure recovery waits for an authoritative upstream signal (§3.4).
  bool get _nativeClosed =>
      widget.prompt.kind == HermesPromptKind.clarify &&
      widget.prompt.multiSelect != null &&
      (const {
            HermesPromptState.responseWindowClosed,
            HermesPromptState.outdated,
          }.contains(widget.prompt.state) ||
          _localResult?.state == HermesPromptAnswerActionState.unavailable ||
          _localResult?.reason == 'native_request_unavailable');

  List<String> get _draftParts => [
    for (final option in _selectableOptions)
      if (_checkedOptionIds.contains(option.id))
        hermesPromptLabelWithoutRecommended(option.label),
    if (_ownAnswerText.isNotEmpty) _ownAnswerText,
  ];

  bool get _hasLateDraft =>
      !_lateDraftSent && !_followUpSent && _draftParts.isNotEmpty;

  Future<void> _sendLateDraft() async {
    if (!_nativeClosed || !_hasLateDraft || _lateDraftSending) return;
    final parts = _draftParts;
    final prompt = widget.prompt;
    final owner = widget.promptOwner;
    final address = widget.conversationAddress;
    final localId = widget.promptLocalMessageId;
    final callback = widget.onSendSelectionText;
    final watch = Stopwatch()..start();
    final fields = {
      'prompt': LogValue.ref(
        LogRef.opaque(prompt.promptId.replaceAll('.', ''), minLength: 14),
      ),
      'draftParts': LogValue.count(parts.length),
    };
    setState(() {
      _lateDraftSending = true;
      _lateDraftFailed = false;
    });
    AppLogger.instance.event(
      LogEvents.chatHermesPromptAnswerStarted,
      fields: {...fields, 'reason': LogValue.token('late_draft_send_started')},
    );
    var sent = false;
    Object? failure;
    try {
      sent =
          await (callback?.call(parts.join(', ')) ?? Future<bool>.value(false));
    } on Object catch (error) {
      failure = error;
    }
    AppLogger.instance.event(
      sent
          ? LogEvents.chatHermesPromptAnswerOk
          : LogEvents.chatHermesPromptAnswerFailed,
      fields: {
        ...fields,
        'reason': LogValue.token(
          sent ? 'late_draft_sent' : 'late_draft_send_refused',
        ),
        'durationMs': LogValue.elapsed(watch.elapsed),
        if (!sent) ...{
          'errorRuntimeType': LogValue.errorType(failure),
          'errorCode': LogValue.errorCode(AppErrorCode.hermesSendRefused),
        },
      },
    );
    if (!mounted ||
        widget.prompt.promptId != prompt.promptId ||
        widget.prompt.promptVersion != prompt.promptVersion ||
        !identical(widget.promptOwner, owner) ||
        widget.conversationAddress != address ||
        widget.promptLocalMessageId != localId) {
      return;
    }
    setState(() {
      _lateDraftSending = false;
      _lateDraftSent = sent;
      _lateDraftFailed = !sent;
      if (sent) _ownAnswerController.clear();
    });
  }

  Future<void> _sendSelection() async {
    if (!_canAnswer) return;
    final selectable = _selectableOptions;
    final native = widget.prompt.multiSelect != null;
    // With no box ticked, an own answer naming one option is that option, the
    // same as on the relay route.
    final named = native && _checkedOptionIds.isEmpty
        ? hermesPromptOptionNamedByOwnAnswer(selectable, _ownAnswerText)
        : null;
    final nativeItems = [
      for (final id in _checkedOptionIds)
        hermesPromptLabelWithoutRecommended(
          selectable.firstWhere((option) => option.id == id).label,
        ),
      if (named != null)
        hermesPromptLabelWithoutRecommended(named.label)
      else if (_ownAnswerText.isNotEmpty)
        _ownAnswerText,
    ];
    final composed = native
        ? (nativeItems.isEmpty
              ? null
              : named != null && widget.prompt.multiSelect == false
              ? HermesPromptComposedAnswer(optionId: named.id)
              : HermesPromptComposedAnswer(
                  optionId: 'other',
                  text: widget.prompt.multiSelect!
                      ? jsonEncode(nativeItems)
                      : _ownAnswerText,
                ))
        : hermesPromptComposedAnswer(
            selectable,
            const {},
            _ownAnswerController.text,
          );
    if (composed == null) return;
    final matches = widget.prompt.options.where(
      (candidate) => candidate.id == composed.optionId,
    );
    // A clarify without the `other` escape cannot carry a text answer; the
    // relay validator forbids one, so this is a guard, not a reachable path.
    if (matches.isEmpty) return;
    await _answer(matches.first, selectionText: composed.text);
  }

  Future<void> _answer(
    HermesPromptOption option, {
    String? selectionText,
  }) async {
    if (!_canAnswer && !_canRetry) return;
    final retry = _canRetry;
    if (retry && option.id != _sentOptionId) return;
    setState(() {
      _submitting = true;
      _localResult = null;
      _sentOptionId = option.id;
      _sentSelectionText = selectionText;
    });
    final watch = Stopwatch()..start();
    final promptId = widget.prompt.promptId;
    final promptVersion = widget.prompt.promptVersion;
    final promptLocalMessageId = widget.promptLocalMessageId;
    final promptOwner = widget.promptOwner;
    final conversationAddress = widget.conversationAddress;
    final onOtherSubmitted = widget.onOtherSubmitted;
    final onSendSelectionText = widget.onSendSelectionText;
    final attempt = const Uuid().v4();
    final fields = {
      ...hermesPromptAnswerFields(
        promptId: promptId,
        promptVersion: promptVersion,
        optionId: option.id,
        localMessageId: promptLocalMessageId,
      ),
      'attempt': LogValue.ref(LogRef.opaque(attempt)),
      'retry': LogValue.flag(retry),
      'prompt': LogValue.ref(
        LogRef.opaque(promptId.replaceAll('.', ''), minLength: 14),
      ),
    };
    AppLogger.instance.event(
      LogEvents.chatHermesPromptAnswerStarted,
      fields: fields,
    );
    bool ownsAnswer() =>
        mounted &&
        widget.conversationAddress == conversationAddress &&
        identical(widget.promptOwner, promptOwner) &&
        widget.prompt.promptId == promptId &&
        widget.prompt.promptVersion == promptVersion &&
        widget.promptLocalMessageId == promptLocalMessageId;
    bool ownsFollowUp() =>
        ownsAnswer() &&
        widget.prompt.ownerEvidence == HermesPromptOwnerEvidence.matching &&
        widget.prompt.multiSelect == null &&
        const {
          HermesPromptState.open,
          HermesPromptState.submitted,
          HermesPromptState.acknowledged,
        }.contains(widget.prompt.state);
    void completeFollowUp() {
      if (!ownsFollowUp() || !identical(_continueFollowUp, completeFollowUp)) {
        return;
      }
      // Claim before awaiting: reconciliation and a late callback can both
      // confirm the same answer while the ordinary text send is still pending.
      _continueFollowUp = null;
      setState(() => _followUpSending = true);
      AppLogger.instance.event(
        LogEvents.chatHermesPromptAnswerStarted,
        fields: {...fields, 'reason': LogValue.token('follow_up_started')},
      );
      runDetachedAction(
        event: LogEvents.chatHermesPromptAnswerFailed,
        fields: {...fields, 'reason': LogValue.token('follow_up_failed')},
        action: () async {
          var sent = false;
          try {
            sent =
                selectionText != null &&
                await (onSendSelectionText?.call(selectionText) ??
                    Future<bool>.value(false));
          } finally {
            // The detached-action owner reports thrown callback failures.
            if (ownsAnswer()) {
              setState(() {
                _followUpSending = false;
                _followUpSent = sent;
                _followUpFailed = !sent;
              });
            }
          }
          // A refused text send must not prefill a replacement conversation.
          if (!sent && !ownsFollowUp()) {
            AppLogger.instance.event(
              LogEvents.chatHermesPromptAnswerBlocked,
              fields: {
                ...fields,
                'reason': LogValue.token('follow_up_owner_changed'),
                'durationMs': LogValue.elapsed(watch.elapsed),
                'errorRuntimeType': LogValue.errorType(
                  StateError('follow_up_owner_changed'),
                ),
                'errorCode': LogValue.errorCode(AppErrorCode.hermesSendRefused),
              },
            );
            return;
          }
          if (!sent) onOtherSubmitted?.call(selectionText);
          AppLogger.instance.event(
            LogEvents.chatHermesPromptAnswerOk,
            fields: {
              ...fields,
              'reason': LogValue.token(
                sent ? 'follow_up_sent' : 'follow_up_prefilled',
              ),
              'durationMs': LogValue.elapsed(watch.elapsed),
            },
          );
        },
      );
    }

    _continueFollowUp =
        widget.prompt.multiSelect == null &&
            option.id == _hermesPromptOtherOptionId
        ? completeFollowUp
        : null;
    HermesPromptAnswerActionResult result;
    try {
      var stopped = false;
      var queued = false;
      var dispatched = _inFlightAnswer != null;
      HermesPromptAnswerActionResult? latest;
      final finished = Completer<bool>();
      _readinessFinished = finished;
      Future<void> pause() async {
        final retry = Completer<bool>();
        final timer = Timer(
          const Duration(milliseconds: 100),
          () => retry.complete(false),
        );
        await Future.any([retry.future, finished.future]);
        timer.cancel();
      }

      Future<HermesPromptAnswerActionResult> deliver() async {
        while (!stopped && ownsAnswer() && _answerMayBePending) {
          final waited = watch.elapsed;
          _waitingForReadiness = false;
          final callback = widget.onAnswer!;
          // Retry joins an HTTP call that outlived the card deadline. Only a
          // completed, explicitly unsent refusal can re-enter this loop.
          final active = _inFlightAnswer ??= withHermesShownPrompt(
            widget.prompt,
            () => callback(promptLocalMessageId, option.id),
            retry: retry,
            answerText: widget.prompt.multiSelect != null
                ? selectionText
                : null,
          );
          late final HermesPromptAnswerActionResult response;
          try {
            response = await active;
          } on Object catch (error) {
            if (stopped) {
              AppLogger.instance.event(
                LogEvents.chatHermesPromptAnswerFailed,
                fields: {
                  ...fields,
                  'reason': LogValue.token('late_callback_failed'),
                  'durationMs': LogValue.elapsed(watch.elapsed),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.hermesPromptAnswerFailed,
                  ),
                },
              );
            }
            rethrow;
          } finally {
            if (identical(_inFlightAnswer, active)) _inFlightAnswer = null;
          }
          latest = response;
          if (stopped &&
              ownsAnswer() &&
              !_submitting &&
              _gaveUp(_localResult) &&
              response.state == HermesPromptAnswerActionState.submitted) {
            // A card deadline never erases a later confirmed server receipt.
            // A Retry already awaiting this call owns its own completion.
            setState(() => _localResult = response);
            AppLogger.instance.event(
              LogEvents.chatHermesPromptAnswerOk,
              fields: {
                ...fields,
                'reason': LogValue.token('late_acknowledged'),
                'durationMs': LogValue.elapsed(watch.elapsed),
                if (response.answerId != null)
                  'answer': LogValue.ref(LogRef.opaque(response.answerId!)),
              },
            );
          }
          if (stopped &&
              (response.state == HermesPromptAnswerActionState.submitted ||
                  (response.answerId != null &&
                      response.answerId == _acceptedAnswerId))) {
            completeFollowUp();
          }
          // Transport startup can replace its route during local preparation.
          // Only an explicitly unsent result may follow that fresh callback;
          // the card's account, prompt and conversation fences still apply.
          final callbackRebound =
              !stopped &&
              ownsAnswer() &&
              _answerMayBePending &&
              !identical(callback, widget.onAnswer) &&
              response.answerId == null &&
              response.state == HermesPromptAnswerActionState.notAttempted &&
              const {
                'route_owner_changed',
                'admission_refused',
              }.contains(response.reason);
          if (callbackRebound) {
            AppLogger.instance.event(
              LogEvents.apiHermesPromptAnswerProgress,
              fields: {
                ...fields,
                'reason': LogValue.token('callback_rebound_no_dispatch'),
                if (response.error != null) ...{
                  'errorRuntimeType': LogValue.errorType(response.error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.hermesSendRefused,
                  ),
                },
              },
            );
          }
          if (!_readinessRefused(response) && !callbackRebound) {
            dispatched =
                response.answerId != null ||
                response.state == HermesPromptAnswerActionState.submitted ||
                response.state == HermesPromptAnswerActionState.submitUnknown;
            if (queued && dispatched) {
              AppLogger.instance.event(
                LogEvents.apiHermesPromptAnswerProgress,
                fields: {
                  ...fields,
                  'reason': LogValue.token('auto_sent_after_ready'),
                  'waitMs': LogValue.elapsed(waited),
                  if (response.answerId != null)
                    'answer': LogValue.ref(LogRef.opaque(response.answerId!)),
                },
              );
            }
            // A transport deadline is unknown. Keep the chosen answer locked
            // while authenticated receipt/event reconciliation can still win.
            if (response.state == HermesPromptAnswerActionState.submitUnknown &&
                widget.prompt.kind == HermesPromptKind.approval) {
              while (!stopped && ownsAnswer() && _answerMayBePending) {
                await pause();
              }
              if (ownsAnswer() &&
                  response.answerId == _acceptedAnswerId &&
                  const {
                    HermesPromptState.submitted,
                    HermesPromptState.acknowledged,
                  }.contains(widget.prompt.state)) {
                return HermesPromptAnswerActionResult(
                  state: HermesPromptAnswerActionState.submitted,
                  answerId: response.answerId,
                );
              }
            }
            return response;
          }
          _waitingForReadiness = true;
          if (!queued) {
            queued = true;
            AppLogger.instance.event(
              LogEvents.apiHermesPromptAnswerProgress,
              fields: {
                ...fields,
                'reason': LogValue.token('queued_while_not_ready'),
              },
            );
          }
          await pause();
        }
        return const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.unavailable,
          reason: 'queued_prompt_unavailable',
        );
      }

      Object? boundaryError;
      try {
        result = await bounded(
          Future.any([
            deliver(),
            finished.future.then((_) async {
              if (ownsAnswer() &&
                  const {
                    HermesPromptState.submitted,
                    HermesPromptState.acknowledged,
                  }.contains(widget.prompt.state)) {
                return latest ??
                    await _inFlightAnswer ??
                    const HermesPromptAnswerActionResult(
                      state: HermesPromptAnswerActionState.unavailable,
                      reason: 'queued_prompt_unavailable',
                    );
              }
              return const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.unavailable,
                reason: 'queued_prompt_unavailable',
              );
            }),
          ]),
          within: const Duration(minutes: 2),
          onTimeout: LogEvents.chatHermesPromptAnswerTimedOut,
          // The terminal event includes the original attempt and prompt IDs.
          reportError: (error, _) => boundaryError = error,
        );
        // log-hygiene: ignore The terminal card event reports the deadline and its error.
      } on TimeoutException catch (error) {
        result = HermesPromptAnswerActionResult(
          state: dispatched || _inFlightAnswer != null
              ? HermesPromptAnswerActionState.submitUnknown
              : HermesPromptAnswerActionState.notAttempted,
          answerId: latest?.answerId,
          reason: dispatched || _inFlightAnswer != null
              ? 'acknowledgement_gave_up'
              : 'readiness_gave_up',
          error: boundaryError ?? error,
        );
      } finally {
        stopped = true;
        if (!finished.isCompleted) finished.complete(false);
        if (identical(_readinessFinished, finished)) _readinessFinished = null;
      }
      // log-hygiene: ignore The card terminal event reports result.error.
    } on HermesMessengerException catch (error) {
      result = HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.notAttempted,
        reason: 'admission_refused',
        error: error,
      );
      // log-hygiene: ignore The card terminal event reports result.error.
    } on LocalDataWorkAdmissionException catch (error) {
      result = HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.notAttempted,
        reason: 'admission_refused',
        error: error,
      );
      // log-hygiene: ignore The terminal event below reports result.error.
    } on Object catch (error) {
      result = HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.notAttempted,
        reason: 'unexpected',
        error: error,
      );
    } finally {
      if (ownsAnswer()) {
        setState(() {
          _submitting = false;
          _waitingForReadiness = false;
        });
      }
    }
    if (result.state == HermesPromptAnswerActionState.submitUnknown &&
        result.answerId != null &&
        result.answerId == _acceptedAnswerId &&
        widget.prompt.multiSelect == null) {
      result = HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
        answerId: result.answerId,
      );
    }
    if (widget.prompt.multiSelect != null && ownsAnswer()) {
      // Settlement can precede the queue callback. Keep its known result in
      // both the visible status and the terminal operation log.
      if (widget.prompt.state == HermesPromptState.acknowledged) {
        result = HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: result.answerId,
          reason: 'native_resolved',
        );
      } else if (const {
        HermesPromptState.responseWindowClosed,
        HermesPromptState.outdated,
      }.contains(widget.prompt.state)) {
        result = HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.unavailable,
          answerId: result.answerId,
          reason: 'native_request_unavailable',
        );
      } else if (result.state == HermesPromptAnswerActionState.submitted) {
        result = HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitUnknown,
          answerId: result.answerId,
          reason: 'native_settlement_pending',
        );
      }
    }
    final event = _gaveUp(result)
        ? LogEvents.chatHermesPromptAnswerTimedOut
        : result.reason == 'unexpected'
        ? LogEvents.chatHermesPromptAnswerFailed
        : switch (result.state) {
            HermesPromptAnswerActionState.submitted =>
              LogEvents.chatHermesPromptAnswerOk,
            HermesPromptAnswerActionState.notAttempted ||
            HermesPromptAnswerActionState.preparationNotStarted =>
              LogEvents.chatHermesPromptAnswerBlocked,
            HermesPromptAnswerActionState.submitUnknown =>
              result.reason == 'native_settlement_pending'
                  ? LogEvents.chatHermesPromptAnswerDegraded
                  : LogEvents.chatHermesPromptAnswerTimedOut,
            HermesPromptAnswerActionState.failed ||
            HermesPromptAnswerActionState.unavailable =>
              LogEvents.chatHermesPromptAnswerDegraded,
          };
    AppLogger.instance.event(
      event,
      fields: {
        ...fields,
        'durationMs': LogValue.elapsed(watch.elapsed),
        'reason': LogValue.token(
          result.reason ??
              (result.state ==
                      HermesPromptAnswerActionState.preparationNotStarted
                  ? 'readiness_not_ready'
                  : result.state == HermesPromptAnswerActionState.notAttempted
                  ? 'admission_refused'
                  : result.state.name),
        ),
        if (result.error case final HermesMessengerException refusal)
          ...refusal.fields,
        if (result.answerId != null)
          'answer': LogValue.ref(LogRef.opaque(result.answerId!)),
        if (result.connectorCode != null)
          'connectorCode': LogValue.token(result.connectorCode!),
        if (result.state != HermesPromptAnswerActionState.submitted) ...{
          'errorRuntimeType': LogValue.errorType(result.error),
          'errorCode': LogValue.errorCode(
            result.connectorCode != null
                ? AppErrorCode.hermesConnectorRefused
                : result.reason == 'native_settlement_pending'
                ? AppErrorCode.hermesPromptSettlementPending
                : result.state == HermesPromptAnswerActionState.submitUnknown ||
                      _gaveUp(result)
                ? AppErrorCode.providerTimeout
                : result.reason == 'unexpected'
                ? AppErrorCode.hermesPromptAnswerFailed
                : AppErrorCode.hermesSendRefused,
          ),
        },
      },
    );
    if (!ownsAnswer()) return;
    setState(
      () => _localResult = result.reason == 'queued_prompt_unavailable'
          ? null
          : result,
    );
    if (result.state == HermesPromptAnswerActionState.submitted) {
      completeFollowUp();
    }
  }

  bool get _answerMayBePending =>
      widget.prompt.state == HermesPromptState.open &&
      widget.prompt.ownerEvidence == HermesPromptOwnerEvidence.matching &&
      widget.prompt.selectedOptionId == null;

  void _finishReadinessWait() {
    final finished = _readinessFinished;
    if (finished != null && !finished.isCompleted) finished.complete(false);
  }

  // These outcomes explicitly guarantee that no durable identity was reserved
  // and no transport mutation was dispatched. Never auto-retry an unknown send.
  bool _readinessRefused(HermesPromptAnswerActionResult result) =>
      result.answerId == null &&
      (result.state == HermesPromptAnswerActionState.preparationNotStarted ||
          (result.state == HermesPromptAnswerActionState.notAttempted &&
              result.reason == 'readiness_not_ready'));

  bool _gaveUp(HermesPromptAnswerActionResult? result) => const {
    'readiness_gave_up',
    'acknowledgement_gave_up',
  }.contains(result?.reason);

  bool get _readinessGaveUp => _gaveUp(_localResult);

  bool get _canRetry =>
      !_submitting &&
      _sentOptionId != null &&
      _answerMayBePending &&
      widget.onAnswer != null &&
      !(widget.prompt.pendingAnswer?.restoreQuarantined ?? false) &&
      (_readinessGaveUp ||
          _localResult?.state == HermesPromptAnswerActionState.failed ||
          (widget.prompt.kind == HermesPromptKind.approval &&
              _answerNotStarted));

  /// One tick row: a fixed, compact line the whole width of which toggles.
  ///
  /// Deliberately not a [CheckboxListTile] — its `minVerticalPadding` plus the
  /// tile's own minimum height made every row roughly twice as tall as its
  /// content, which is what turned a four-option question into a scrolling
  /// wall on a phone.
  Widget _checkRow(BuildContext context, HermesPromptOption option) {
    final checked = _checkedOptionIds.contains(option.id);
    final recommended = hermesPromptLabelIsRecommended(option.label);
    final shown = hermesPromptLabelWithoutRecommended(option.label);
    final l10n = AppLocalizations.of(context)!;
    final tag = l10n.hermesPromptRecommendedTag;
    return Semantics(
      key: ValueKey('hermes-prompt-check-${option.id}'),
      container: true,
      button: true,
      toggled: checked,
      enabled: _canAnswer,
      label: recommended ? '$shown, $tag' : shown,
      // One node per row: the checkbox, the ink and the label would otherwise
      // read out as three, and the tag would be announced twice.
      onTap: _canAnswer ? () => _toggleChecked(option.id, !checked) : null,
      child: ExcludeSemantics(
        // The transcript paints its own canvas colour, so the row needs its
        // own Material or the ink has nowhere to go (a framework assertion,
        // now that every clarify shows rows).
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: _canAnswer
                ? () => _toggleChecked(option.id, !checked)
                : null,
            borderRadius: AppRadius.rS,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Checkbox(
                      value: checked,
                      onChanged: _canAnswer
                          ? (value) => _toggleChecked(option.id, value ?? false)
                          : null,
                      activeColor: context.chroma.accent,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: _optionLabelText(context, shown, recommended),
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

  /// The row label, with the recommendation carried as an inline tag so it
  /// wraps with the text instead of squeezing a long label at text scale 2.
  Widget _optionLabelText(
    BuildContext context,
    String shown,
    bool recommended,
  ) {
    final text = Theme.of(context).textTheme;
    if (!recommended) return Text(shown, style: text.bodyMedium);
    final l10n = AppLocalizations.of(context)!;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: shown),
          const WidgetSpan(child: SizedBox(width: AppSpacing.s)),
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: context.chroma.accentContainer,
                borderRadius: AppRadius.rXS,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.xs,
                  vertical: 1,
                ),
                child: Text(
                  l10n.hermesPromptRecommendedTag,
                  key: const ValueKey('hermes-prompt-recommended-tag'),
                  style: text.labelSmall?.copyWith(
                    color: context.chroma.accent,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      style: text.bodyMedium,
    );
  }

  /// The inline own-answer field: the escape, without leaving the card.
  Widget _ownAnswerField(BuildContext context, AppLocalizations l10n) {
    final hint = l10n.hermesPromptOwnAnswerHint;
    final multiSelect = widget.prompt.multiSelect == true;
    final field = TextField(
      key: const ValueKey('hermes-prompt-own-answer'),
      controller: _ownAnswerController,
      enabled: _canAnswer || (_nativeClosed && !_lateDraftSending),
      minLines: 1,
      maxLines: 3,
      textInputAction: multiSelect || _nativeClosed
          ? TextInputAction.newline
          : TextInputAction.send,
      onSubmitted: multiSelect || _nativeClosed
          ? null
          : (_) => _sendSelection(),
      keyboardType: TextInputType.multiline,
      style: Theme.of(context).textTheme.bodyMedium,
      decoration: InputDecoration(
        isDense: true,
        // labelText, not hintText: it survives as the field's accessible name
        // once the user starts typing, and showing both would say the same
        // words twice the moment the field takes focus.
        labelText: hint,
        // The app fills its inputs, which on the card's own surface would
        // stack a second plate and make the field read as another button.
        filled: false,
        suffixIcon: multiSelect || _nativeClosed || _followUpSent
            ? null
            : IconButtonTheme(
                // InputDecorator flattens its suffix colour across all states;
                // restore the app theme so disabled keeps its standard colour.
                data: Theme.of(context).iconButtonTheme,
                child: IconButton(
                  key: const ValueKey('hermes-prompt-own-send'),
                  tooltip: l10n.sendMessage,
                  color: context.chroma.textPrimary,
                  visualDensity: VisualDensity.standard,
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: _canAnswer && _ownAnswerText.isNotEmpty
                      ? _sendSelection
                      : null,
                  icon: Icon(
                    AppIcons.arrowUpward,
                    semanticLabel: l10n.sendMessage,
                  ),
                ),
              ),
        constraints: const BoxConstraints(minHeight: 44),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.m,
          vertical: AppSpacing.m,
        ),
        border: OutlineInputBorder(
          borderRadius: PlatformUI.inputBorderRadius,
          borderSide: BorderSide(color: context.chroma.borderSubtle),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: PlatformUI.inputBorderRadius,
          borderSide: BorderSide(color: context.chroma.borderSubtle),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: PlatformUI.inputBorderRadius,
          borderSide: BorderSide(color: context.chroma.accent),
        ),
      ),
    );
    // Keep hardware Enter aligned with the IME send action even though the
    // field can grow to display several lines.
    return CallbackShortcuts(
      bindings: multiSelect || _nativeClosed
          ? const {}
          : {
              const SingleActivator(LogicalKeyboardKey.enter): _sendSelection,
              const SingleActivator(LogicalKeyboardKey.numpadEnter):
                  _sendSelection,
            },
      child: field,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final pendingOption =
        _sentOptionId ?? widget.prompt.pendingAnswer?.optionId;
    final footer = HermesPromptCardFooter(
      agentName: AgentIdentityScope.nameOf(context),
      prompt: widget.prompt,
      canSubmit: widget.onAnswer != null,
      denied: _denied,
      nativeClosed: _nativeClosed,
      lateDraftSent: _lateDraftSent,
      lateDraftFailed: _lateDraftFailed,
      hasLateDraft: _hasLateDraft,
      followUpSending: _followUpSending,
      followUpFailed: _followUpFailed,
      followUpSent: _followUpSent,
      answerMayBePending: _answerMayBePending,
      answerNotStarted: _answerNotStarted,
      submitting: _submitting,
      localResult: _localResult,
    );
    final sending = footer.approvalSending;
    final checking = _checkboxAnswering;
    final selectable = _selectableOptions;
    final approval = widget.prompt.kind == HermesPromptKind.approval;
    // A local send in flight is still awaiting an answer, not a closed request.
    final awaitingAnswer =
        (_localResult == null || _answerNotStarted) &&
        widget.prompt.state == HermesPromptState.open &&
        widget.prompt.selectedOptionId == null &&
        widget.prompt.pendingAnswer == null &&
        widget.prompt.ownerEvidence == HermesPromptOwnerEvidence.matching &&
        widget.onAnswer != null;
    return PermissionRequestCard(
      key: ValueKey('hermes-prompt-${widget.promptLocalMessageId}'),
      icon: approval ? AppIcons.lock : AppIcons.helpOutline,
      tone: approval && awaitingAnswer
          ? AgentWorkbenchTone.attention
          : AgentWorkbenchTone.neutral,
      // Only a request that can still be answered is waiting; the state line
      // below says what happened to one that no longer can.
      badge: approval && awaitingAnswer
          ? l10n.agentPermissionWaitingForConfirmation
          : null,
      title: approval
          ? l10n.agentApprovalTitle(AgentIdentityScope.nameOf(context))
          : null,
      description: approval ? null : widget.body ?? Text(widget.prompt.body),
      detail: approval ? widget.body ?? Text(widget.prompt.body) : null,
      actions: sending
          ? const []
          : _canRetry
          ? [
              PermissionRequestAction(
                label: l10n.retry,
                onPressed: () => _answer(
                  widget.prompt.options.firstWhere(
                    (o) => o.id == _sentOptionId,
                  ),
                  selectionText: _sentSelectionText,
                ),
              ),
            ]
          : approval || !checking
          ? [
              for (final option
                  in approval ? widget.prompt.options : selectable)
                PermissionRequestAction(
                  key: ValueKey('hermes-prompt-option-${option.id}'),
                  label: option.label,
                  busy: approval && _submitting && _sentOptionId == option.id,
                  onPressed: _canAnswer && !_readinessGaveUp
                      ? () => _answer(option)
                      : null,
                  icon:
                      !approval &&
                          (_sentOptionId ?? widget.prompt.selectedOptionId) ==
                              option.id
                      ? AppIcons.check
                      : switch (option.style) {
                          HermesPromptOptionStyle.primary => AppIcons.check,
                          HermesPromptOptionStyle.danger => AppIcons.close,
                          null => null,
                        },
                  style: switch (option.style) {
                    HermesPromptOptionStyle.primary =>
                      PermissionRequestActionStyle.primary,
                    HermesPromptOptionStyle.danger =>
                      PermissionRequestActionStyle.danger,
                    null => PermissionRequestActionStyle.neutral,
                  },
                ),
            ]
          : const [],
      content: sending
          ? Semantics(
              key: const ValueKey('hermes-prompt-sending'),
              container: true,
              liveRegion: true,
              label:
                  '${widget.prompt.options.firstWhere((o) => o.id == pendingOption).label}, ${l10n.sending}',
              child: ExcludeSemantics(
                child: Row(
                  children: [
                    const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Text(
                        widget.prompt.options
                            .firstWhere((o) => o.id == pendingOption)
                            .label,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : approval
          ? null
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (checking || _ownAnswerAnswering) ...[
                  if (checking)
                    for (final option in selectable) ...[
                      _checkRow(context, option),
                      if (option != selectable.last)
                        const SizedBox(height: AppSpacing.xs),
                    ],
                  if (_ownAnswerAnswering &&
                      !_lateDraftSent &&
                      (_canAnswer || _ownAnswerText.isNotEmpty)) ...[
                    if (checking) const SizedBox(height: AppSpacing.m),
                    _ownAnswerField(context, l10n),
                  ],
                  if (_nativeClosed && _hasLateDraft) ...[
                    const SizedBox(height: AppSpacing.m),
                    HermesPromptLateDraftAction(
                      busy: _lateDraftSending,
                      onPressed: _sendLateDraft,
                    ),
                  ],
                  if (widget.prompt.multiSelect == true && !_nativeClosed) ...[
                    const SizedBox(height: AppSpacing.m),
                    HermesPromptMultiSendAction(
                      enabled: _canAnswer && _hasAnswerToSend,
                      onPressed: _sendSelection,
                    ),
                  ],
                ],
              ],
            ),
      footer: sending ? null : footer.buildFooter(context),
    );
  }
}

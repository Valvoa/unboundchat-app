// SPDX-License-Identifier: MIT
part of 'hermes_message_history.dart';

/// The one quiet delivery mark that sits after the time under a sent message.
///
/// It replaces both the permanent `👀`/`✅` emoji chip and the word "Sent".
/// Never a tap target and never announced twice: the icon is decorative, the
/// [Semantics] label is the only thing a screen reader reads.
class _HermesTurnGlyph extends StatelessWidget {
  const _HermesTurnGlyph({
    required this.messageId,
    required this.icon,
    required this.color,
    required this.label,
  });

  /// Small enough to read as punctuation on the time, not as a control.
  static const double _size = 13;

  final int messageId;
  final IconData icon;
  final Color color;
  final String label;

  /// The glyph for one user message, or null when nothing should be drawn.
  ///
  /// Order matters. A message still in our own outbox shows the clock whatever
  /// the relay once said, because a reaction left over from an earlier attempt
  /// must never claim that THIS copy arrived. The failure delivery states fall
  /// through to null on purpose: they keep their honest text row and its
  /// Retry/Cancel/Send-again buttons, and a tick beside "Not sent" would be a
  /// contradiction.
  static Widget? resolve(
    BuildContext context, {
    required int messageId,
    required HermesMessageDeliveryStatus? status,
    required HermesTurnSignal? signal,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final muted = chroma.textDisabled;
    Widget glyph(IconData icon, Color color, String label) => _HermesTurnGlyph(
      messageId: messageId,
      icon: icon,
      color: color,
      label: label,
    );
    switch (status) {
      case HermesMessageDeliveryStatus.queued:
        return glyph(AppIcons.schedule, muted, l10n.hermesDeliveryQueued);
      case HermesMessageDeliveryStatus.sending:
        return glyph(AppIcons.schedule, muted, l10n.hermesDeliverySending);
      case HermesMessageDeliveryStatus.notSent:
      case HermesMessageDeliveryStatus.needsReview:
      case HermesMessageDeliveryStatus.canceled:
      case HermesMessageDeliveryStatus.stoppedRetrying:
        return null;
      case HermesMessageDeliveryStatus.sent:
      case null:
        break;
    }
    switch (signal) {
      case HermesTurnSignal.pickedUp:
        return glyph(
          AppIcons.checkCheck,
          muted,
          l10n.agentWorkingStatus(AgentIdentityScope.nameOf(context)),
        );
      case HermesTurnSignal.completed:
        return glyph(
          AppIcons.checkCheck,
          chroma.accent,
          l10n.agentTurnCompleted(AgentIdentityScope.nameOf(context)),
        );
      case HermesTurnSignal.failed:
        return glyph(
          AppIcons.warning,
          chroma.danger,
          l10n.agentTurnFailed(AgentIdentityScope.nameOf(context)),
        );
      case null:
        break;
    }
    if (status == HermesMessageDeliveryStatus.sent) {
      return glyph(AppIcons.check, muted, l10n.hermesDeliverySent);
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => Semantics(
    key: ValueKey('hermes-turn-signal-$messageId'),
    container: true,
    label: label,
    child: ExcludeSemantics(
      child: Icon(icon, size: _size, color: color),
    ),
  );
}

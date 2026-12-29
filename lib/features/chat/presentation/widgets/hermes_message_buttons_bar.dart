// SPDX-License-Identifier: MIT
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/permission_request_card.dart';
import '../../../hermes/hermes_outbox.dart';
import '../../../hermes/hermes_stock_commands.dart';
import '../../domain/hermes_message_buttons.dart';
import 'message_link_opener.dart';

/// A row's newest exact reply, shared by all buttons in that row.
final class HermesButtonPress {
  const HermesButtonPress({required this.column, required this.messageId});
  final int column;
  final int messageId;
}

/// Transcript-owned actions: selection is derived from replies, never stored.
class HermesMessageButtonsBar extends StatelessWidget {
  const HermesMessageButtonsBar({
    super.key,
    required this.rows,
    required this.targetLocalMessageId,
    required this.canReply,
    this.presses = const {},
    this.deliveries = const {},
    this.onSend,
    this.onRetry,
  });
  final List<List<HermesMessageButton>> rows;
  final int targetLocalMessageId;
  final bool canReply;
  final Map<int, HermesButtonPress> presses;
  final Map<int, HermesMessageDelivery> deliveries;
  final Future<void> Function(int, String)? onSend;
  final ValueChanged<int>? onRetry;

  Future<void> _send(BuildContext context, HermesMessageButton button) async {
    final callback = onSend;
    if (!canReply || callback == null) return;
    final text = button.send!;
    if (isHermesStockCommand(text)) {
      final l10n = AppLocalizations.of(context)!;
      final agentName = AgentIdentityScope.nameOf(context);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.agentButtonConfirmTitle(agentName)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.agentButtonConfirmBody(agentName)),
              const SizedBox(height: AppSpacing.m),
              SelectableText(text, style: AppTypography.mono),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l10n.hermesButtonConfirmSend),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }
    await callback(targetLocalMessageId, text);
  }

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 520),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var row = 0; row < rows.length; row++) ...[
          if (row > 0) const SizedBox(height: AppSpacing.s),
          Row(
            children: [
              for (var column = 0; column < rows[row].length; column++) ...[
                if (column > 0) const SizedBox(width: AppSpacing.s),
                Expanded(child: _button(context, rows[row][column])),
              ],
            ],
          ),
        ],
      ],
    ),
  );

  Widget _button(BuildContext context, HermesMessageButton button) {
    final press = presses[button.row];
    final selected = button.send != null && press?.column == button.column;
    final delivery = selected ? deliveries[press!.messageId] : null;
    final pending =
        delivery?.status == HermesMessageDeliveryStatus.queued ||
        delivery?.status == HermesMessageDeliveryStatus.sending;
    final failed =
        delivery != null &&
        !pending &&
        delivery.status != HermesMessageDeliveryStatus.sent;
    final enabled = button.url != null || (canReply && onSend != null);
    final hint = button.send ?? button.url!;
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      button: true,
      label: button.text,
      hint: failed ? '$hint\n${l10n.hermesButtonFailed}' : hint,
      selected: selected,
      child: Tooltip(
        message: failed ? '$hint\n${l10n.hermesButtonFailed}' : hint,
        child: OutlinedButton(
          key: ValueKey(
            'hermes-button-$targetLocalMessageId-${button.row}-${button.column}',
          ),
          style: neutralMessageActionStyle().merge(
            OutlinedButton.styleFrom(
              shape: RoundedRectangleBorder(borderRadius: AppRadius.rPill),
              side: BorderSide(
                color: selected
                    ? context.chroma.accentBorder
                    : context.chroma.borderSubtle,
              ),
            ).merge(
              selected
                  ? OutlinedButton.styleFrom(
                      foregroundColor: failed
                          ? context.chroma.danger
                          : context.chroma.accent,
                      backgroundColor: context.chroma.accentContainer,
                    )
                  : null,
            ),
          ),
          onPressed: !enabled
              ? null
              : () {
                  if (button.url case final url?) {
                    openMessageLink(url);
                  } else if (failed) {
                    // A press that can no longer be retried (cancelled, or
                    // stopped for review) must not leave the button stuck:
                    // it sends anew, exactly like a first tap.
                    if (delivery.canRetry) {
                      onRetry?.call(press!.messageId);
                    } else {
                      _send(context, button);
                    }
                  } else if (!selected) {
                    _send(context, button);
                  }
                },
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (selected) ...[
                if (pending)
                  SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      value: MediaQuery.disableAnimationsOf(context)
                          ? 0.5
                          : null,
                    ),
                  )
                else
                  Icon(failed ? AppIcons.warning : AppIcons.check, size: 16),
                const SizedBox(width: AppSpacing.xs),
              ],
              Flexible(
                child: Text(
                  button.text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
              if (button.url != null) ...[
                const SizedBox(width: AppSpacing.xs),
                const Icon(AppIcons.openInNew, size: 16),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

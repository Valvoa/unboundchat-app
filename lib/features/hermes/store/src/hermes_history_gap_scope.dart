// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';

/// Whether the outer delivery row's chat shows the history-gap notice.
///
/// A gap row is recorded per agent epoch, after every event in its range
/// already existed on the relay. So the notice belongs to a chat only when
/// that chat's own older history can be missing: the chat has a legacy route
/// (its saved time is only the discovery time), the chat already existed when
/// the gap was recorded, or a receipt of the gap names the chat. A chat made
/// after every gap of its agent shows nothing. The rules are checked cheapest
/// first, and the result is one column, so a second rule turning true while
/// the notice is already shown changes nothing.
///
/// The expression is correlated with the outer `hermes_channel_bindings` and
/// `hermes_gateway_accounts` rows of the delivery query. Gap rows are never
/// changed here.
Expression<bool> hermesHistoryGapNoticeShown(AppDatabase db) {
  final channels = db.hermesChannelBindings;
  final gateways = db.hermesGatewayAccounts;
  final gaps = db.hermesHistoryGaps;
  final gapRows = db.selectOnly(gaps)
    ..addColumns([gaps.id])
    ..where(
      gaps.gatewayAccountId.equalsExp(gateways.id) &
          CaseWhenExpression<bool>(
            cases: [
              CaseWhen(
                channels.routeKind
                    .equalsValue(HermesConversationRouteKind.thread)
                    .not(),
                then: const Constant(true),
              ),
              // Drift stores whole seconds; a tie keeps the notice.
              CaseWhen(
                gaps.createdAt.isBiggerOrEqual(channels.createdAt),
                then: const Constant(true),
              ),
            ],
            orElse: _receiptNamesChat,
          ),
    );
  return existsQuery(gapRows);
}

/// A receipt of the gap names the outer chat's channel.
///
/// Every step that could throw sits behind a CASE, which SQLite evaluates in
/// order: a document that is not valid JSON or not an array is read as `[]`,
/// and only object elements are asked for `channelId`. A plain channel id
/// (printable ASCII, no quote or backslash) is written into the JSON text
/// unchanged, so its absence from the text decides without parsing.
const _receiptNamesChat = CustomExpression<bool>(r'''
CASE
  WHEN instr(hermes_history_gaps.missed_messages_json,
             hermes_channel_bindings.channel_id) = 0
   AND hermes_channel_bindings.channel_id NOT GLOB '*[^ -~]*'
   AND instr(hermes_channel_bindings.channel_id, '"') = 0
   AND instr(hermes_channel_bindings.channel_id, '\') = 0
  THEN 0
  ELSE EXISTS(
    SELECT 1 FROM json_each(
      CASE WHEN json_valid(hermes_history_gaps.missed_messages_json) = 1 THEN
        CASE WHEN json_type(hermes_history_gaps.missed_messages_json) = 'array'
          THEN hermes_history_gaps.missed_messages_json ELSE '[]' END
      ELSE '[]' END
    ) AS receipt
    WHERE CASE WHEN receipt.type = 'object'
            THEN json_extract(receipt.value, '$.channelId') END
          = hermes_channel_bindings.channel_id
  )
END''', precedence: Precedence.primary);

// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_tech_info_sheet.dart';

void main() {
  test('search breakdown follows the ledger component, not live messages', () {
    const liveMessageWebSearchUsed = false;
    const ledgerSearchCost = 0.004;

    expect(liveMessageWebSearchUsed, isFalse);
    expect(shouldShowConversationSearchCostBreakdown(ledgerSearchCost), isTrue);
    expect(shouldShowConversationSearchCostBreakdown(0), isFalse);
  });

  test('tiny positive conversation cost remains visibly non-zero', () {
    expect(formatConversationCost(0.00005), r'$0.000050');
    expect(formatConversationCost(0.00005), isNot(r'$0.00'));
    expect(formatConversationCost(0.000000001), isNot(r'$0.00'));
    expect(formatConversationCost(0), r'$0.00');
  });
}

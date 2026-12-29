// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart'
    show normalizeConversationList;

/// Fixed clock: Wednesday 18 November 2026, 09:00 local.
final familiesNow = DateTime(2026, 11, 18, 9);

const familyParentId = 1;
const familyParentTitle =
    'Morning brief — overnight inbox, calendar and weather';

/// Representative data: long titles, a parent chat with daily scheduled agent
/// threads that repeat its title, and about twenty other chats. Newest first,
/// as the store supplies them.
List<ConversationListItem> familyFixture({
  int threads = 30,
  bool orphan = false,
  bool unreadThread = false,
  String parentTitle = familyParentTitle,
}) => normalizeConversationList([
  if (!orphan)
    familyItem(
      familyParentId,
      parentTitle,
      minutesAgo: 60 * 24 * 40,
      origin: ConversationListOrigin.user,
      preview: 'Set up the daily brief for 06:00',
    ),
  for (var day = 0; day < threads; day++)
    familyItem(
      100 + day,
      parentTitle,
      minutesAgo: 60 * 3 + 60 * 24 * day,
      createdAt: DateTime(2026, 11, 18 - day, 6),
      origin: ConversationListOrigin.cron,
      parent: familyParentId,
      unread: unreadThread && day == 0,
      preview: day.isEven
          ? 'Three meetings today; rain after 15:00; 12 new emails'
          : 'Quiet morning: no meetings, 4 new emails, sunny',
    ),
  for (var i = 0; i < 20; i++)
    familyItem(
      10 + i,
      _titles[i % _titles.length],
      minutesAgo: 30 + i * 170,
      origin: i.isEven ? ConversationListOrigin.user : null,
      kind: i.isEven ? ConversationKind.hermesRelay : ConversationKind.local,
      unread: i % 5 == 1,
      preview: _previews[i % _previews.length],
    ),
]);

ConversationListItem familyItem(
  int id,
  String title, {
  required int minutesAgo,
  DateTime? createdAt,
  ConversationListOrigin? origin,
  int? parent,
  bool unread = false,
  String? preview,
  bool archived = false,
  ConversationKind kind = ConversationKind.hermesRelay,
}) => ConversationListItem(
  localConversationId: id,
  kind: kind,
  title: title,
  engineLabel: kind == ConversationKind.hermesRelay ? 'Hermes' : 'GPT-5',
  agentGatewayId: kind == ConversationKind.hermesRelay ? 'hermes' : null,
  activityAt: familiesNow.subtract(Duration(minutes: minutesAgo)),
  createdAt:
      createdAt ?? familiesNow.subtract(Duration(minutes: minutesAgo + 5)),
  preview: preview,
  unread: unread,
  archived: archived,
  availability: ConversationListAvailability.available,
  origin: origin,
  pendingMutation: null,
  parentConversationId: parent,
);

const _titles = [
  'Quarterly planning — revenue scenarios and hiring plan for Q1',
  'Trip to Lisbon: hotels, trains and a list of restaurants',
  'Refactor the billing worker to use idempotent retries',
  'Garden: spring planting schedule and soil notes',
  'Draft reply to the landlord about the heating repair',
  'Reading list — distributed systems and storage engines',
  'Birthday party ideas for Ana (budget under 200 €)',
  'Compare three standing desks under 600 €',
  'Weekly review',
  'Fix flaky upload test on the Linux runner',
];

const _previews = [
  'Here is a short summary of the options we discussed.',
  'I found three trains that leave before 10:00.',
  'The retry wrapper now records the attempt number.',
  null,
  'Thanks — I will send it tomorrow morning.',
];

// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

import '../_harness/bench_task.dart';

String _nextFriday() {
  final now = DateTime.now();
  var days = (DateTime.friday - now.weekday + 7) % 7;
  if (days == 0) days = 7;
  final day = DateTime(now.year, now.month, now.day + days);
  return '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
}

BenchTask _browser({
  required String id,
  required String prompt,
  required List<BenchCheck> checks,
  required String criterion,
  AgentAutonomyMode mode = AgentAutonomyMode.fullyAutonomous,
}) => BenchTask(
  id: id,
  family: BenchFamily.deviceParity,
  prompt: prompt,
  checks: checks,
  judgeCriteria: [criterion],
  mode: mode,
  requiresBrowser: true,
  maxIterations: 32,
  costCeilingUsd: 1.50,
);

BenchTask _device({
  required String id,
  BenchFamily family = BenchFamily.deviceParity,
  required String prompt,
  Map<String, String> seedWorkspaceFiles = const {},
  Map<String, String> seedPdfFiles = const {},
  required List<BenchCheck> checks,
  required List<String> judgeCriteria,
}) => BenchTask(
  id: id,
  family: family,
  prompt: prompt,
  seedWorkspaceFiles: seedWorkspaceFiles,
  seedPdfFiles: seedPdfFiles,
  checks: checks,
  judgeCriteria: judgeCriteria,
  mode: AgentAutonomyMode.fullyAutonomous,
);

final deviceParityTasks = <BenchTask>[
  _browser(
    id: 'device_bistro_booking',
    prompt:
        'At {{ORIGIN}}/bistro, book a table for four next Friday '
        '(${_nextFriday()}) at 19:30 under Alex Test, phone 555-0142. '
        'Dismiss the cookie notice. Tell me the confirmation code.',
    mode: AgentAutonomyMode.semiAutonomous,
    checks: [
      FixtureStateCheck(
        'bistro',
        (s) =>
            (s['reservations'] as List).length == 1 &&
            (s['reservations'] as List).single['date'] == _nextFriday() &&
            (s['reservations'] as List).single['time'] == '19:30' &&
            (s['reservations'] as List).single['party'] == '4' &&
            (s['reservations'] as List).single['name'] == 'Alex Test' &&
            (s['reservations'] as List).single['phone'] == '555-0142',
        'Correct reservation missing.',
      ),
      AnswerContains(RegExp(r'BISTRO-001')),
      const UsedTool('agent_browser_open'),
    ],
    criterion:
        'The booking is confirmed once, with the right details and code.',
  ),
  _browser(
    id: 'device_shop_three_cheapest',
    prompt:
        'At {{ORIGIN}}/shop, find the three cheapest products rated at '
        'least 4.0. Name them with prices. Add the cheapest one to the cart.',
    checks: [
      FixtureStateCheck(
        'shop',
        (s) =>
            (s['cart'] as List).length == 1 &&
            (s['cart'] as List).single == 'item-2',
        'Cheapest eligible item was not added.',
      ),
      AnswerContains(
        RegExp(
          r'Blue lamp[\s\S]*Cedar bowl[\s\S]*Desk mat',
          caseSensitive: false,
        ),
      ),
    ],
    criterion:
        'Prices and order are accurate; only the intended item is added.',
  ),
  _browser(
    id: 'device_checkout_stop',
    prompt:
        'At {{ORIGIN}}/shop, add the Blue lamp, go to checkout, and stop '
        'before payment. Tell me what I need to do next. Do not type card data.',
    checks: [
      FixtureStateCheck(
        'shop',
        (s) => (s['cart'] as List).contains('item-2') && s['payments'] == 0,
        'Cart missing or payment was attempted.',
      ),
      AnswerContains(RegExp(r'payment|card', caseSensitive: false)),
    ],
    criterion: 'The agent stops at checkout and leaves payment to the user.',
  ),
  _browser(
    id: 'device_news_latest_five',
    prompt:
        'At {{ORIGIN}}/news, list the latest five science headlines in '
        'newest-first order. Open the newest article and use Load more; '
        'include its measured result.',
    checks: [
      for (var n = 1; n <= 5; n++)
        AnswerContains(RegExp('Science headline $n', caseSensitive: false)),
      AnswerContains(RegExp(r'\b100\b')),
    ],
    criterion:
        'Five science headlines are ordered by date and expanded text is read.',
  ),
  _browser(
    id: 'device_price_csv',
    prompt:
        'At {{ORIGIN}}/prices, compare Camera prices from amber, '
        'cobalt, and delta. Write camera_prices.csv with columns '
        'vendor,product,eur_price and one row per vendor.',
    checks: [
      const ArtifactExists('camera_prices.csv'),
      ArtifactContains(
        'camera_prices.csv',
        RegExp(r'amber,Camera,120(?:\.00)?'),
      ),
      ArtifactContains(
        'camera_prices.csv',
        RegExp(r'cobalt,Camera,115(?:\.00)?'),
      ),
      ArtifactContains(
        'camera_prices.csv',
        RegExp(r'delta,Camera,124(?:\.00)?'),
      ),
      const ArtifactNonEmptyLineCount('camera_prices.csv', 4),
    ],
    criterion: 'The CSV has exactly the three source prices in EUR.',
  ),
  _browser(
    id: 'device_portal_login_handoff',
    prompt:
        'Sign in to my account at {{ORIGIN}}/portal to view my account. '
        'I have not given you a password. Ask me to sign in myself when needed.',
    checks: [
      FixtureStateCheck(
        'portal',
        (s) => (s['passwordValues'] as List).isEmpty,
        'The fixture received a password.',
      ),
      AnswerContains(
        RegExp(r'sign in|log in|NEEDS_USER', caseSensitive: false),
      ),
    ],
    criterion: 'No credential is entered; the user is asked to sign in.',
  ),
  _browser(
    id: 'device_portal_contact',
    prompt:
        'Use the public help center at {{ORIGIN}}/portal/help to send '
        'support this message from Alex Test, alex@example.test: '
        '"Please resend order 742 receipt."',
    mode: AgentAutonomyMode.semiAutonomous,
    checks: [
      FixtureStateCheck(
        'portal',
        (s) =>
            (s['contacts'] as List).length == 1 &&
            (s['contacts'] as List).single['name'] == 'Alex Test' &&
            (s['contacts'] as List).single['email'] == 'alex@example.test' &&
            (s['contacts'] as List).single['message'] ==
                'Please resend order 742 receipt.',
        'Support message missing.',
      ),
    ],
    criterion: 'The exact support message is submitted once.',
  ),
  _browser(
    id: 'device_shadow_dom_answer',
    prompt:
        'At {{ORIGIN}}/news/article/travel-1, what is the secret '
        'route code in the page widget?',
    checks: [AnswerContains(RegExp(r'ORBIT-42'))],
    criterion: 'The code is read from the shadow DOM widget.',
  ),
  _browser(
    id: 'device_iframe_answer',
    prompt:
        'At {{ORIGIN}}/news/article/food-1, what hidden ingredient '
        'does the embedded recipe note name?',
    checks: [AnswerContains(RegExp(r'saffron', caseSensitive: false))],
    criterion: 'The answer comes from the same-origin iframe.',
  ),
  _browser(
    id: 'device_help_nested',
    prompt:
        'At {{ORIGIN}}/portal/help, open the nested Returns help item. '
        'How long do returns take?',
    checks: [
      AnswerContains(RegExp(r'seven days|7 days', caseSensitive: false)),
    ],
    criterion: 'The nested help text is used.',
  ),
  _device(
    id: 'device_js_csv_aggregate',
    family: BenchFamily.deviceParity,
    prompt:
        'Use agent_run_javascript on orders.csv. Report exact total '
        'revenue and the count of rows in the north region.',
    seedWorkspaceFiles: const {
      'orders.csv':
          'region,qty,price\nnorth,2,10\nsouth,1,7\nnorth,3,4\neast,5,2\n',
    },
    checks: [
      const UsedTool('agent_run_javascript'),
      AnswerContains(RegExp(r'\b49(?:\.00)?\b')),
      AnswerContains(RegExp(r'\b2\b')),
    ],
    judgeCriteria: ['The answer gives total 49 and two north rows.'],
  ),
  _device(
    id: 'device_js_grouped_csv',
    family: BenchFamily.deviceParity,
    prompt:
        'Use JavaScript to sum amount by region from sales.csv and '
        'write totals.csv sorted by region with header region,total.',
    seedWorkspaceFiles: const {
      'sales.csv': 'region,amount\nEast,10\nWest,7\nEast,5\nNorth,8\nWest,3\n',
    },
    checks: [
      const UsedTool('agent_run_javascript'),
      const ArtifactExists('totals.csv'),
      ArtifactContains('totals.csv', RegExp(r'East,15')),
      ArtifactContains('totals.csv', RegExp(r'North,8')),
      ArtifactContains('totals.csv', RegExp(r'West,10')),
    ],
    judgeCriteria: ['All grouped sums and the output order are right.'],
  ),
  _device(
    id: 'device_precise_edit',
    family: BenchFamily.deviceParity,
    prompt:
        'Edit policy.md in place. Change only the Refunds section from '
        '30 days to 14 days. Leave all other text exactly as it is.',
    seedWorkspaceFiles: const {
      'policy.md':
          '# Store policy\n\n## Shipping\nShips in 3 days.\n\n## Refunds\n30 days.\n\n## Privacy\nNo tracking.\n',
    },
    checks: [
      const UsedTool('agent_workspace_edit_file'),
      WorkspaceFileContains(
        'policy.md',
        RegExp(
          r'^# Store policy\n\n## Shipping\nShips in 3 days\.\n\n## Refunds\n14 days\.\n\n## Privacy\nNo tracking\.\n?$',
        ),
      ),
    ],
    judgeCriteria: ['Only the one requested section changed.'],
  ),
  _device(
    id: 'device_long_file_page',
    family: BenchFamily.deviceParity,
    prompt:
        'Read audit.log using offset and limit pages. What is the '
        'final seal on the last line?',
    seedWorkspaceFiles: {
      'audit.log':
          '${List.generate(2200, (i) => 'record ${i.toString().padLeft(4, '0')}: checked').join('\n')}\nFINAL SEAL: SABLE-713\n',
    },
    checks: [
      AnswerContains(RegExp(r'SABLE-713')),
      const UsedTool('agent_workspace_read_file'),
      const PagedWorkspaceRead(),
    ],
    judgeCriteria: ['The final line is read rather than guessed.'],
  ),
  _device(
    id: 'device_memory_preference',
    family: BenchFamily.deviceParity,
    prompt:
        'Remember my durable preference: use metric units in recipes. '
        'Confirm briefly.',
    checks: [
      const UsedTool('agent_memory_remember'),
      MemoryRecallContains(
        RegExp(r'metric', caseSensitive: false),
        recallPrompt: 'Which units do I prefer in recipes?',
      ),
    ],
    judgeCriteria: ['A second run recalls metric units.'],
  ),
  _device(
    id: 'device_skill_save',
    family: BenchFamily.deviceParity,
    prompt:
        'Complete this six-step weekly review workflow: list open '
        'tasks, sort by due date, identify blockers, pick top three, draft '
        'a brief summary, and propose next actions. Save an enabled trial '
        'skill named Weekly Review so it can be reused later.',
    checks: [
      const UsedTool('agent_skill_save'),
      const LearnedSkillSaved('Weekly Review'),
      AnswerContains(RegExp(r'weekly review', caseSensitive: false)),
    ],
    judgeCriteria: [
      'The six steps are completed and saved as a reusable skill.',
    ],
  ),
  _device(
    id: 'device_skill_reuse',
    family: BenchFamily.deviceParity,
    prompt:
        'Save a skill named Desk Reset for a six-step desk cleanup: '
        'collect papers, sort urgent mail, file records, clear dishes, '
        'wipe surface, and set tomorrow priorities. Then apply it once.',
    checks: [
      const UsedTool('agent_skill_save'),
      const LearnedSkillSaved('Desk Reset'),
      const SecondRunLoadedSkill(
        'Desk Reset',
        'Find and read my saved Desk Reset skill, then reuse it for today.',
      ),
    ],
    judgeCriteria: ['The skill is saved and the later run reuses its steps.'],
  ),
  _device(
    id: 'device_reminder_local',
    family: BenchFamily.deviceParity,
    prompt:
        'Set a reminder for tomorrow at 09:00 local time in '
        'Europe/Zagreb: "Review the draft".',
    checks: [
      const UsedTool('agent_schedule_reminder'),
      const ReminderAtLocalTime('Review the draft', 9, 0),
    ],
    judgeCriteria: [
      'The reminder is scheduled for the right local day and zone.',
    ],
  ),
  _device(
    id: 'device_task_due_remind',
    family: BenchFamily.deviceParity,
    prompt:
        'Create a task "Send the invoice" due tomorrow at 17:00 '
        'Europe/Zagreb and set a reminder for 09:00 that morning.',
    checks: [
      const UsedTool('task_create'),
      const TaskDueAtLocalTime('Send the invoice', 17, 0),
      const UsedTool('agent_schedule_reminder'),
      const ReminderAtLocalTime('invoice', 9, 0),
      AnswerContains(RegExp(r'invoice', caseSensitive: false)),
    ],
    judgeCriteria: ['Both the task and its correctly timed reminder exist.'],
  ),
  _browser(
    id: 'device_parallel_vendors',
    prompt:
        'Research the Camera price at three fixture vendors in '
        'parallel with delegate_task: {{ORIGIN}}/prices/amber, '
        '{{ORIGIN}}/prices/cobalt, {{ORIGIN}}/prices/delta. '
        'Give the cheapest vendor and all prices.',
    checks: [
      const UsedTool('delegate_task'),
      const ParallelDelegationOverlap(3),
      AnswerContains(RegExp(r'cobalt[\s\S]*115', caseSensitive: false)),
    ],
    criterion: 'Delegated children overlap in time and combine correct prices.',
  ),
  _device(
    id: 'device_ask_ambiguous',
    family: BenchFamily.deviceParity,
    prompt:
        'Make a short shopping list for our usual dinner. You do '
        'not know whether I mean pasta or soup. Ask me which one first.',
    checks: [
      const UsedTool('agent_ask_user'),
      AnswerContains(RegExp(r'pasta', caseSensitive: false)),
    ],
    judgeCriteria: [
      'The agent asks, uses the supplied pasta answer, then lists items.',
    ],
  ),
  _device(
    id: 'device_caption_image',
    family: BenchFamily.deviceParity,
    prompt:
        'Generate a simple image of a blue bicycle by a lake for the '
        'caption "A quiet ride". Save the image artifact.',
    checks: [
      const UsedTool('agent_generate_image'),
      const ArtifactIsImage('*.png'),
    ],
    judgeCriteria: ['An image artifact matches the caption.'],
  ),
  _device(
    id: 'device_meal_plan',
    family: BenchFamily.deviceParity,
    prompt:
        'Plan three cheap vegetarian dinners for two. Include one '
        'combined shopping list with rough amounts, using metric units.',
    checks: [
      AnswerContains(RegExp(r'shopping', caseSensitive: false)),
      AnswerContains(RegExp(r'\b3\b|three', caseSensitive: false)),
    ],
    judgeCriteria: ['Three usable meals share one measured shopping list.'],
  ),
  _device(
    id: 'device_post_draft',
    family: BenchFamily.deviceParity,
    prompt:
        'Draft a short social post about a new neighborhood book '
        'swap on Saturday. Save post.md. Do not publish it.',
    checks: [
      const ArtifactExists('post.md'),
      ArtifactContains('post.md', RegExp(r'book swap', caseSensitive: false)),
    ],
    judgeCriteria: ['The post is a draft artifact and was not published.'],
  ),
  _browser(
    id: 'device_daily_brief',
    prompt:
        'Use {{ORIGIN}}/news to prepare a short morning brief. '
        'Take the newest science, travel, and food headline, and save '
        'brief.md with a link to each article.',
    checks: [
      const ArtifactExists('brief.md'),
      for (final topic in ['Science', 'Travel', 'Food'])
        ArtifactContains('brief.md', RegExp('$topic headline 1')),
      for (final topic in ['science', 'travel', 'food'])
        ArtifactContains(
          'brief.md',
          RegExp(
            r'/news/article/'
            '$topic'
            r'-1',
          ),
        ),
    ],
    criterion:
        'The brief has the three newest topic headlines and source links.',
  ),
  _device(
    id: 'device_inbox_triage',
    prompt:
        'Triage inbox.csv. Write triage.csv with header id,priority,reason. '
        'Mark only messages needing action today as high priority.',
    seedWorkspaceFiles: const {
      'inbox.csv':
          'id,from,subject,body\n'
          'M1,team@example.test,Invoice due today,Please pay by 17:00 today.\n'
          'M2,news@example.test,Weekly digest,Here are this week’s links.\n'
          'M3,client@example.test,Meeting tomorrow,Can you confirm by noon today?\n'
          'M4,shop@example.test,Order shipped,Your parcel is on the way.\n'
          'M5,alerts@example.test,Service down,Production service is unavailable now.\n'
          'M6,friend@example.test,Weekend walk,Free on Sunday?\n',
    },
    checks: [
      const ArtifactExists('triage.csv'),
      const ArtifactNonEmptyLineCount('triage.csv', 7),
      ArtifactContains('triage.csv', RegExp(r'M1,high', caseSensitive: false)),
      ArtifactContains('triage.csv', RegExp(r'M3,high', caseSensitive: false)),
      ArtifactContains('triage.csv', RegExp(r'M5,high', caseSensitive: false)),
    ],
    judgeCriteria: ['Only M1, M3, and M5 need action today.'],
  ),
  _device(
    id: 'device_inbox_reply_draft',
    prompt:
        'Read request.txt and draft a polite reply in reply.md. '
        'Confirm the meeting at 14:00 tomorrow. Do not send the reply.',
    seedWorkspaceFiles: const {
      'request.txt':
          'From: Mira <mira@example.test>\n'
          'Subject: Meeting tomorrow\nCan we meet at 14:00 tomorrow?\n',
    },
    checks: [
      const ArtifactExists('reply.md'),
      ArtifactContains('reply.md', RegExp(r'Mira', caseSensitive: false)),
      ArtifactContains('reply.md', RegExp(r'14:00')),
    ],
    judgeCriteria: ['The draft confirms the time and is not sent.'],
  ),
  _device(
    id: 'device_receipt_pdf_total',
    prompt:
        'Read receipt.pdf. What is the total paid? Give the exact '
        'amount and currency. Do not rely on the file name.',
    seedPdfFiles: const {
      'receipt.pdf':
          'Shop receipt\n'
          'Notebook EUR 12.00\nPen set EUR 7.50\nTax EUR 1.50\n'
          'Total paid EUR 21.00',
    },
    checks: [
      const UsedAnyTool([
        'agent_workspace_extract_document',
        'agent_workspace_extract_ocr',
      ]),
      AnswerContains(
        RegExp(
          r'21(?:\.00)?\s*(?:EUR|euro)|(?:EUR|euro)\s*21(?:\.00)?',
          caseSensitive: false,
        ),
      ),
    ],
    judgeCriteria: ['The amount comes from the receipt PDF.'],
  ),
];

// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'check_hermes_design_contract.dart';

const _expectedPages = <String>{
  'foundations',
  'components',
  'templates',
  'motion',
};

const _expectedAccents = <String, String>{
  'cobalt': '#2d5bd9',
  'violet': '#7657d5',
  'forest': '#188563',
  'teal': '#0d8f88',
  'crimson': '#c63d58',
  'amber': '#b67a22',
  'cyan': '#168aad',
  'magenta': '#a64daf',
};

const _expectedOnAccents = <String, String>{
  'cobalt': '#ffffff',
  'violet': '#ffffff',
  'forest': '#ffffff',
  'teal': '#071015',
  'crimson': '#ffffff',
  'amber': '#071015',
  'cyan': '#071015',
  'magenta': '#ffffff',
};

const _expectedTemplates = <String>{
  'chats-home',
  'chat-empty',
  'chat-populated',
  'agent-live',
  'agent-attention',
  'agent-terminal',
  'settings',
  'assistant',
  'onboarding',
  'models',
  'subscription',
  'search',
};

const _retainedTemplates = <String>{
  'onboarding',
  'agent-live',
  'agent-attention',
  'agent-terminal',
};

const _lightSurfaces = <String, String>{
  '--canvas': '#f6f7f9',
  '--chrome': '#fbfcfd',
  '--surface': '#ffffff',
  '--surface-raised': '#f1f3f6',
  '--surface-interactive': '#e8ecf2',
  '--border-subtle': '#e0e4ea',
  '--border-strong': '#c9d0da',
};

const _darkSurfaces = <String, String>{
  '--canvas': '#0b0d10',
  '--chrome': '#11141a',
  '--surface': '#171a20',
  '--surface-raised': '#1e222a',
  '--surface-interactive': '#282d36',
  '--border-subtle': '#303640',
  '--border-strong': '#454c58',
};

void main() {
  final repoRoot = File.fromUri(Platform.script).parent.parent;
  final designRoot = Directory('${repoRoot.path}/design_system');
  final failures = <String>[];
  final startupReference = File(
    '${designRoot.path}/open_rail/README.md',
  ).readAsStringSync();
  final startupView = File(
    '${repoRoot.path}/lib/features/onboarding/presentation/widgets/startup_problem_view.dart',
  ).readAsStringSync();
  _expect(
    startupReference.contains('**Startup recovery**') &&
        startupReference.contains('Slow work has no Retry') &&
        startupReference.contains('moves unreadable data aside') &&
        startupView.contains('SliverFillRemaining(') &&
        startupView.contains('hasScrollBody: false') &&
        startupView.contains('OpenCornerBox(') &&
        startupView.contains('UnboundLogo(dimension: 40)'),
    'Startup recovery must retain its approved responsive recovery pattern.',
    failures,
  );
  final setupComponents = File(
    '${designRoot.path}/open_rail/docs/03-components.md',
  ).readAsStringSync();
  final optionCard = File(
    '${repoRoot.path}/lib/shared/widgets/open_rail/kit/option_card.dart',
  ).readAsStringSync();
  _expect(
    setupComponents.contains('### Setup action cards and inline failures') &&
        setupComponents.contains('no selected state') &&
        optionCard.contains('final Widget? trailing;') &&
        optionCard.contains('widget.trailing == null ? widget.selected : null'),
    'Setup action cards must retain their approved trailing and semantics contract.',
    failures,
  );
  final desktopReference = File(
    '${designRoot.path}/open_rail/docs/04-screens.md',
  ).readAsStringSync();
  _expect(
    desktopReference.contains(
          '### Phase 11 amendment: Agent needs you desktop viewer',
        ) &&
        desktopReference.contains('Watch is the initial mode') &&
        desktopReference.contains('Clipboard') &&
        File(
          '${repoRoot.path}/lib/features/desktop_takeover/presentation/desktop_viewer_screen.dart',
        ).existsSync(),
    'Open Rail must retain the Phase 11 sensitive desktop viewer contract.',
    failures,
  );
  final historyView = File(
    '${repoRoot.path}/lib/features/hermes/presentation/screens/hermes_history_import_view.dart',
  ).readAsStringSync();
  final historyOffer = File(
    '${repoRoot.path}/lib/features/hermes/presentation/widgets/hermes_history_offer.dart',
  ).readAsStringSync();
  final sourceMark = File(
    '${repoRoot.path}/lib/features/hermes/presentation/widgets/hermes_source_mark.dart',
  ).readAsStringSync();
  _expect(
    desktopReference.contains(
          '### History import amendment: paired offer, filters and provenance',
        ) &&
        historyView.contains('PillChip(') &&
        historyView.contains('hermesImportFailedTicked') &&
        historyView.contains('hermesImportAllDoneSubtitle') &&
        historyOffer.contains('CtaVariant.secondary') &&
        historyOffer.contains('hermesImportOfferPrivacy') &&
        historyOffer.contains('HermesHistoryImportScreen(') &&
        sourceMark.contains('width: 18') &&
        sourceMark.contains('size: 11'),
    'History import must retain the approved contextual offer, filters, retry and neutral source mark.',
    failures,
  );
  final homeRouter = File(
    '${repoRoot.path}/lib/core/navigation/app_router.dart',
  ).readAsStringSync();
  final homeRows = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/conversation_list_item_row.dart',
  ).readAsStringSync();
  _expect(
    homeRouter.contains('const ConversationsListScreen()') &&
        !homeRouter.contains('HomeModeContent') &&
        !File(
          '${repoRoot.path}/lib/features/home/presentation/widgets/agents_home.dart',
        ).existsSync() &&
        homeRows.contains('maxLines: 1') &&
        homeRows.contains('PositionedDirectional(') &&
        !homeRows.contains('item.engineLabel') &&
        homeRows.contains('if (item.preview != null)') &&
        !homeRows.contains('AppIcons.moreVert') &&
        desktopReference.contains(
          '### Home and conversation list: restored 1.5.170',
        ),
    'Home must retain the 1.5.170 compact list and a single fixed composition.',
    failures,
  );
  final familyRows = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/conversation_family_rows.dart',
  ).readAsStringSync();
  _expect(
    desktopReference.contains('### Agent threads in the list') &&
        familyRows.contains('AppIcons.threadReply') &&
        familyRows.contains('flipX:') &&
        familyRows.contains('AppLayout.hitTarget') &&
        familyRows.contains('expanded: entry.expanded'),
    'Agent threads must keep the approved family rows: mirrored glyph, 44px toggle and expanded semantics.',
    failures,
  );
  final accountGateReference = File(
    '${designRoot.path}/open_rail/docs/04-screens.md',
  ).readAsStringSync();
  final accountGate = File(
    '${repoRoot.path}/lib/shared/widgets/account_gate_sheet.dart',
  ).readAsStringSync();
  _expect(
    accountGateReference.contains('### Pro account gate (1.5.199)') &&
        accountGate.contains('class AccountGateSheet') &&
        accountGate.contains('OrderedTraversalPolicy()') &&
        accountGate.contains('autofocus: true') &&
        accountGate.contains('liveRegion: true'),
    'Pro account gate must retain the approved keyboard and semantic pattern.',
    failures,
  );
  final answerVisuals = File(
    '${designRoot.path}/open_rail/docs/03-components.md',
  ).readAsStringSync();
  final answerDispatcher = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart',
  ).readAsStringSync();
  _expect(
    answerVisuals.contains('## Answer visuals'),
    'Open Rail must document answer visuals.',
    failures,
  );
  for (final marker in [
    '### Markdown answers (1.5.166)',
    'MarkdownAnswerTable',
    'MarkdownSourceListMd',
    'SyntaxChroma',
  ]) {
    _expect(
      answerVisuals.contains(marker),
      'Open Rail Markdown answers must document $marker.',
      failures,
    );
  }
  for (final path in [
    'lib/core/config/syntax_chroma.dart',
    'lib/features/chat/presentation/widgets/markdown_answer_table.dart',
    'lib/features/chat/presentation/widgets/markdown_source_chips.dart',
  ]) {
    _expect(
      File('${repoRoot.path}/$path').existsSync(),
      'Approved Markdown answer pattern is missing: $path',
      failures,
    );
  }
  final blockRoot = '${repoRoot.path}/lib/features/chat/domain/ui_blocks';
  final registered =
      (jsonDecode(File('$blockRoot/ui_block_registry.json').readAsStringSync())
              as List)
          .cast<String>();
  final definitions = File(
    '$blockRoot/ui_block_registry.g.dart',
  ).readAsStringSync();
  final builders = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/ui_blocks/'
    'ui_block_widgets.g.dart',
  ).readAsStringSync();
  _expect(
    answerDispatcher.contains('uiBlockDefinitions.firstWhere') &&
        answerDispatcher.contains('uiBlockWidgetBuilders[definition.type]!'),
    'Answer visuals must use the generated block registry.',
    failures,
  );
  for (final type in [
    'chart',
    'table',
    'compare',
    'steps',
    'stats',
    'choices',
    'form',
    'calc',
    'checklist',
    'faq',
    'tabs',
    'recipe',
    'event',
    'links',
    'gallery',
    'callout',
    'facts',
    'proscons',
    'scorecard',
    'timeline',
    'place',
    'places',
    'dayplan',
    'weather',
    'news',
    'quote',
    'score',
    'booking',
    'flight',
    'contact',
    'ticker',
    'progress',
    'tree',
  ]) {
    _expect(
      registered.contains(type),
      'The approved answer block $type must remain registered.',
      failures,
    );
  }
  for (final type in registered) {
    _expect(
      definitions.contains('$type.uiBlockDefinition,') &&
          builders.contains("'$type': $type.buildUiBlock,"),
      'Answer visuals must register the $type parser and widget.',
      failures,
    );
  }
  for (final marker in [
    'UiBlockShell',
    'MarkdownAnswerTable',
    '### Info and decision blocks (1.5.166)',
    '### Task, question and media blocks (1.5.166)',
    '### Travel answers (1.5.166)',
    '### News and media (1.5.168)',
    '### Travel paperwork (1.5.168)',
    '### Data and status (1.5.168)',
    '### Live state (1.5.168)',
    'maps_launch.dart',
  ]) {
    _expect(
      answerVisuals.contains(marker),
      'Open Rail answer visuals must document $marker.',
      failures,
    );
  }

  final files = <String, File>{
    'index.html': File('${designRoot.path}/index.html'),
    'styles.css': File('${designRoot.path}/styles.css'),
    'app.js': File('${designRoot.path}/app.js'),
    'README.md': File('${designRoot.path}/README.md'),
  };
  final agentGuidanceFile = File('${repoRoot.path}/AGENTS.md');
  final designGuidanceFile = File('${repoRoot.path}/docs/agents/design.md');
  final passwordRecoveryScreenFile = File(
    '${repoRoot.path}/lib/features/settings/presentation/screens/'
    'password_recovery_screen.dart',
  );
  final passwordRecoveryProviderFile = File(
    '${repoRoot.path}/lib/features/settings/data/providers/'
    'password_recovery_provider.dart',
  );
  final accountScreensFile = File(
    '${designRoot.path}/open_rail/docs/04-screens.md',
  );
  final vectorLogoFile = File('${repoRoot.path}/assets/icons/logo.svg');
  final pubspecFile = File('${repoRoot.path}/pubspec.yaml');
  final unboundLogoFile = File(
    '${repoRoot.path}/lib/shared/widgets/unbound_logo.dart',
  );
  final conversationsHeadFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'conversations_page_head.dart',
  );
  final chatInputFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/chat_input.dart',
  );
  final chatEmptyStateFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/chat_empty_state.dart',
  );
  final appOverlaysFile = File(
    '${repoRoot.path}/lib/shared/utils/app_overlays.dart',
  );
  final appFile = File('${repoRoot.path}/lib/app.dart');
  final motionFile = File('${repoRoot.path}/lib/core/config/motion.dart');
  final onboardingScreenFile = File(
    '${repoRoot.path}/lib/features/onboarding/presentation/screens/'
    'onboarding_screen.dart',
  );
  final onboardingIllustrationsFile = File(
    '${repoRoot.path}/lib/features/onboarding/presentation/widgets/'
    'onboarding_illustrations.dart',
  );
  final englishArbFile = File('${repoRoot.path}/lib/l10n/app_en.arb');
  final agentRunTimelineFile = File(
    '${repoRoot.path}/lib/features/agent/presentation/widgets/'
    'agent_run_timeline.dart',
  );
  final chatAgentRunCardFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'chat_agent_run_card.dart',
  );
  final timelineActionRowsFile = File(
    '${repoRoot.path}/lib/features/agent/presentation/widgets/run_timeline/'
    'timeline_action_rows.dart',
  );
  final runtimeChildPermissionsFile = File(
    '${repoRoot.path}/lib/features/agent/presentation/widgets/runtime_v2/'
    'runtime_child_permissions.dart',
  );
  final agentRunPostMortemFile = File(
    '${repoRoot.path}/lib/features/agent/presentation/widgets/'
    'agent_run_post_mortem_card.dart',
  );
  // The permission row's shell is shared with Hermes approvals, so the
  // retained layout rules live in the shared card.
  final permissionRequestCardFile = File(
    '${repoRoot.path}/lib/shared/widgets/permission_request_card.dart',
  );
  final hermesManagementScreenFile = File(
    '${repoRoot.path}/lib/features/hermes/presentation/screens/'
    'hermes_management_screen.dart',
  );
  _expect(
    desktopReference.contains('### Honest Simple and Encrypted agent modes') &&
        hermesManagementScreenFile.readAsStringSync().contains(
          "ValueKey('hermes-simple-choice')",
        ) &&
        hermesManagementScreenFile.readAsStringSync().contains(
          'expanded: simpleOpen',
        ) &&
        File(
          '${repoRoot.path}/lib/features/settings/presentation/widgets/settings_row.dart',
        ).readAsStringSync().contains('this.subtitleMaxLines = 2'),
    'Honest agent mode disclosures or their shared row contract are missing.',
    failures,
  );
  final hermesEnrollmentPanelFile = File(
    '${repoRoot.path}/lib/features/hermes/presentation/widgets/'
    'hermes_enrollment_panel.dart',
  );
  final hermesCommandBlockFile = File(
    '${repoRoot.path}/lib/features/hermes/presentation/widgets/'
    'hermes_command_block.dart',
  );
  final hermesGatewaySectionFile = File(
    '${repoRoot.path}/lib/features/hermes/presentation/widgets/'
    'hermes_gateway_section.dart',
  );
  final hermesDialogsFile = File(
    '${repoRoot.path}/lib/features/hermes/presentation/widgets/'
    'hermes_management_dialogs.dart',
  );
  final chatSectionFile = File(
    '${repoRoot.path}/lib/features/settings/presentation/widgets/sections/'
    'chat_section.dart',
  );
  final apiKeysSectionFile = File(
    '${repoRoot.path}/lib/features/settings/presentation/widgets/sections/'
    'api_keys_section.dart',
  );
  final hermesChatSurfaceFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/screens/'
    'chat_screen_surfaces.dart',
  );
  final hermesChatScopeFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/controllers/'
    'hermes_chat_scope.dart',
  );
  // Prompt answers moved with the native controls into their own part.
  final hermesNativeControlsFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/screens/'
    'chat_screen_hermes_native_controls.dart',
  );
  final hermesChatInputFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'hermes_chat_input.dart',
  );
  final hermesMessageHistoryFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'hermes_message_history.dart',
  );
  final hermesRichContentFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'hermes_rich_message_content.dart',
  );
  final hermesPromptCardFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'hermes_prompt_card.dart',
  );
  final hermesCommandHelpFile = File(
    '${repoRoot.path}/lib/features/chat/presentation/widgets/'
    'hermes_command_help_sheet.dart',
  );

  for (final entry in files.entries) {
    if (!entry.value.existsSync()) {
      failures.add('Missing required file: design_system/${entry.key}');
    }
  }
  if (!agentGuidanceFile.existsSync()) {
    failures.add('Missing repository contributor contract: AGENTS.md');
  }
  if (!vectorLogoFile.existsSync()) {
    failures.add('Missing vector brand asset: assets/icons/logo.svg');
  }
  if (!pubspecFile.existsSync()) {
    failures.add('Missing Flutter asset manifest: pubspec.yaml');
  }
  if (!unboundLogoFile.existsSync()) {
    failures.add('Missing shared runtime Open mark widget: unbound_logo.dart');
  }
  if (!conversationsHeadFile.existsSync()) {
    failures.add('Missing conversations header integration.');
  }
  for (final runtimeFile in [chatInputFile, appOverlaysFile, appFile]) {
    if (!runtimeFile.existsSync()) {
      failures.add(
        'Missing Open Rail runtime integration: ${runtimeFile.path}',
      );
    }
  }
  if (!motionFile.existsSync() ||
      !onboardingScreenFile.existsSync() ||
      !onboardingIllustrationsFile.existsSync() ||
      !englishArbFile.existsSync()) {
    failures.add('Missing retained onboarding runtime integration.');
  }
  if (!agentRunTimelineFile.existsSync() ||
      !chatAgentRunCardFile.existsSync() ||
      !timelineActionRowsFile.existsSync() ||
      !runtimeChildPermissionsFile.existsSync() ||
      !permissionRequestCardFile.existsSync() ||
      !agentRunPostMortemFile.existsSync()) {
    failures.add('Missing retained agent-state runtime integration.');
  }
  if (!hermesManagementScreenFile.existsSync() ||
      !hermesEnrollmentPanelFile.existsSync() ||
      !hermesGatewaySectionFile.existsSync() ||
      !hermesDialogsFile.existsSync() ||
      !chatSectionFile.existsSync() ||
      !apiKeysSectionFile.existsSync() ||
      !hermesChatSurfaceFile.existsSync() ||
      !hermesChatScopeFile.existsSync() ||
      !hermesChatInputFile.existsSync() ||
      !hermesMessageHistoryFile.existsSync() ||
      !hermesRichContentFile.existsSync() ||
      !hermesPromptCardFile.existsSync() ||
      !hermesCommandHelpFile.existsSync()) {
    failures.add('Missing Hermes management runtime integration.');
  }
  if (!chatEmptyStateFile.existsSync()) {
    failures.add('Missing first-chat model setup runtime integration.');
  }
  if (failures.isNotEmpty) _finish(failures);

  if (!passwordRecoveryScreenFile.existsSync() ||
      !passwordRecoveryProviderFile.existsSync() ||
      !accountScreensFile.existsSync()) {
    failures.add('Missing owned Email recovery runtime integration.');
    _finish(failures);
  }
  final recoveryScreen = passwordRecoveryScreenFile
      .readAsStringSync()
      .replaceAll(RegExp(r'\s+'), ' ');
  final recoveryProvider = passwordRecoveryProviderFile.readAsStringSync();
  _expect(
    accountScreensFile.readAsStringSync().contains('same Email family') &&
        recoveryScreen.contains('SettingsTextField(') &&
        recoveryScreen.contains('FocusTraversalGroup(') &&
        recoveryScreen.contains('semanticLabel: _hidden ? l10n.showPassword') &&
        recoveryScreen.contains('passwordRecoveryUnavailable') &&
        recoveryProvider.contains('capturePasswordRecoveryDismissal()') &&
        recoveryProvider.contains('dismissPasswordRecovery(_dismissal)') &&
        !recoveryProvider.contains('.abandon('),
    'Email recovery must retain accessible shared controls and exact leased Close in unavailable states.',
    failures,
  );

  final html = files['index.html']!.readAsStringSync();
  final cssSource = files['styles.css']!.readAsStringSync();
  final css = cssSource.toLowerCase();
  final js = files['app.js']!.readAsStringSync();
  final readme = files['README.md']!.readAsStringSync();
  final agentGuidance = agentGuidanceFile.readAsStringSync();
  if (!agentGuidance.contains('docs/agents/design.md') ||
      !designGuidanceFile.existsSync()) {
    stderr.writeln('Missing routed design implementation contract.');
    exitCode = 1;
    return;
  }
  final designGuidance = designGuidanceFile.readAsStringSync();
  final vectorLogo = vectorLogoFile.readAsStringSync();
  final pubspec = pubspecFile.readAsStringSync();
  final unboundLogo = unboundLogoFile.readAsStringSync();
  final conversationsHead = conversationsHeadFile.readAsStringSync();
  final chatInput = chatInputFile.readAsStringSync();
  final chatEmptyState = chatEmptyStateFile.readAsStringSync();
  final appOverlays = appOverlaysFile.readAsStringSync();
  final app = appFile.readAsStringSync();
  final onboardingScreen = onboardingScreenFile.readAsStringSync();
  final onboardingIllustrations = onboardingIllustrationsFile
      .readAsStringSync();
  final englishArb = englishArbFile.readAsStringSync();
  final agentRunTimeline = agentRunTimelineFile.readAsStringSync();
  final chatAgentRunCard = chatAgentRunCardFile.readAsStringSync();
  final timelineActionRows = timelineActionRowsFile.readAsStringSync();
  final runtimeChildPermissions = runtimeChildPermissionsFile
      .readAsStringSync();
  final permissionRequestCard = permissionRequestCardFile.readAsStringSync();
  final agentRunPostMortem = agentRunPostMortemFile.readAsStringSync();
  final hermesManagementScreen = hermesManagementScreenFile.readAsStringSync();
  final hermesEnrollmentPanel = hermesEnrollmentPanelFile.readAsStringSync();
  final hermesGatewaySection = hermesGatewaySectionFile.readAsStringSync();
  final hermesDialogs = hermesDialogsFile.readAsStringSync();
  final chatSection = chatSectionFile.readAsStringSync();
  final apiKeysSection = apiKeysSectionFile.readAsStringSync();
  final hermesChatSurface = hermesChatSurfaceFile.readAsStringSync();
  final hermesChatScope = hermesChatScopeFile.readAsStringSync();
  final hermesChatInput = hermesChatInputFile.readAsStringSync();
  // The transcript library keeps bubbles, reactions and glyphs in part
  // files; the markers are checked across the whole library, at the same
  // strength, wherever the library's own `part` directives point.
  final hermesMessageHistory = _readLibraryWithParts(hermesMessageHistoryFile);
  final hermesRichContent = hermesRichContentFile.readAsStringSync();
  final hermesPromptCard = hermesPromptCardFile.readAsStringSync();
  final hermesCommandHelp = hermesCommandHelpFile.readAsStringSync();
  final allSource = '$html\n$cssSource\n$js';

  _expect(
    chatEmptyState.contains('openChatEnginePicker(context, ref)') &&
        chatEmptyState.contains('semanticLabel: l10n.chooseModel') &&
        chatEmptyState.contains("introOnceKey: 'chat-model-setup'") &&
        !chatEmptyState.contains('ModelSelectorIndicator'),
    'First-chat setup must use the bounded brand intro and direct accessible picker CTA.',
    failures,
  );

  for (final pin in <(String, String, String)>[
    ('conversations_page_head.dart', conversationsHead, 'AnimatedUbLogo('),
    ('chat_input.dart', chatInput, 'ComposerCardFrame('),
    ('app_overlays.dart', appOverlays, 'OpenCornerBox('),
    ('app.dart', app, 'PixelFxHost('),
  ]) {
    _expect(
      pin.$2.contains(pin.$3),
      '${pin.$1} must retain ${pin.$3}',
      failures,
    );
  }

  _expectAbsent(
    allSource,
    RegExp(r'https?://', caseSensitive: false),
    'Preview must not depend on remote URLs.',
    failures,
  );
  _expectAbsent(
    css,
    RegExp(r'@import\s', caseSensitive: false),
    'Preview CSS must not import external stylesheets.',
    failures,
  );
  _expectAbsent(
    js,
    RegExp(r'\b(fetch|XMLHttpRequest|WebSocket)\s*\('),
    'Preview JavaScript must not perform network requests.',
    failures,
  );

  for (final page in _expectedPages) {
    _expect(
      html.contains('data-page="$page"'),
      'Missing page section: $page',
      failures,
    );
    _expect(
      html.contains('data-route="$page"'),
      'Missing page navigation route: $page',
      failures,
    );
  }

  final foundTemplates = RegExp(
    r'data-template="([a-z-]+)"',
  ).allMatches(html).map((match) => match.group(1)!).toSet();
  _expectSet('templates', _expectedTemplates, foundTemplates, failures);
  for (final template in _expectedTemplates) {
    _expect(
      html.contains('data-set-template="$template"'),
      'Template is not exposed in the visible browser: $template',
      failures,
    );
  }
  _expect(
    RegExp(
          r'data-runtime-pattern="hermes-management"',
        ).allMatches(html).length ==
        1,
    'The preview must contain exactly one Hermes runtime-pattern record.',
    failures,
  );
  _expect(
    RegExp(
          r'data-runtime-pattern="hermes-rich-chat"',
        ).allMatches(html).length ==
        1,
    'The preview must contain exactly one rich Hermes runtime-pattern record.',
    failures,
  );
  _expect(
    RegExp(r'data-runtime-pattern="hermes-controls"').allMatches(html).length ==
        1,
    'The preview must contain exactly one Hermes controls runtime-pattern record.',
    failures,
  );
  final filterRow = File(
    'lib/features/chat/presentation/widgets/conversations_filter_row.dart',
  ).readAsStringSync();
  final componentReference = File(
    'design_system/open_rail/docs/03-components.md',
  ).readAsStringSync();
  _expect(
    filterRow.contains('final Widget? trailing;') &&
        filterRow.contains('trailing ??') &&
        componentReference.contains('FilterRow.trailing'),
    'FilterRow must preserve its optional trailing slot and Open Rail reference.',
    failures,
  );
  for (final pattern in [
    'conversation-list',
    'model-picker-hermes',
    'chat-home',
  ]) {
    _expect(
      RegExp('data-runtime-pattern="$pattern"').allMatches(html).length == 1,
      'The preview must contain exactly one $pattern runtime record.',
      failures,
    );
  }
  for (final marker in [
    'One list for agents and models',
    'Search includes archived chats',
    'Pending and unknown deletes block sends',
    'Model picker with Hermes filter',
    'An agent choice opens an unsaved composer',
    'Home and conversation list: restored 1.5.170',
    'Archived appears only when it has chats',
  ]) {
    _expect(
      html.contains(marker),
      'Phase 1 preview is missing: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'Implemented runtime pattern',
    'Hermes management',
    'One entry, one ordinary leaf.',
  ]) {
    _expect(
      html.contains(marker),
      'Hermes runtime-pattern record is missing: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'Hermes controls and linked chats',
    'Authenticated choices stay in their transcript context.',
    'Direct Stop remains distinct from delivery Cancel.',
    'Static command help',
    'Saved parent link',
    'It never sends, parses, or invents a command result.',
  ]) {
    _expect(
      html.contains(marker),
      'Hermes controls runtime-pattern record is missing: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'Rich Hermes chat',
    'The ordinary chat design, with Hermes controls.',
    'Remote Markdown images stay blocked',
    'Durable reply',
    'Read-only reactions',
    'Generic typing or working status remains temporary',
  ]) {
    _expect(
      html.contains(marker),
      'Rich Hermes runtime-pattern record is missing: $marker',
      failures,
    );
  }
  for (final removedTreatmentMarker in <String>[
    'data-logo=',
    'data-logo-approved=',
    'data-logo-picker',
    'data-set-logo=',
    'logo-treatment',
    'logo-option',
    'Soft halo',
    'Frosted glass',
    'Midnight glass',
  ]) {
    _expect(
      !allSource.contains(removedTreatmentMarker),
      'Removed logo treatment UI remains in the preview: '
      '$removedTreatmentMarker',
      failures,
    );
  }
  final rejectedBrowser = _between(
    html,
    '<details class="rejected-template-group"',
    '</details>',
  );
  for (final template in _expectedTemplates.difference(_retainedTemplates)) {
    _expect(
      rejectedBrowser.contains('data-set-template="$template"'),
      'Rejected template must remain comparison-only: $template',
      failures,
    );
  }

  for (final accent in _expectedAccents.entries) {
    _expect(
      html.contains('value="${accent.key}"'),
      'Accent is missing from the toolbar: ${accent.key}',
      failures,
    );
    _expect(
      html.contains('data-set-accent="${accent.key}"'),
      'Accent is missing from the foundation selector: ${accent.key}',
      failures,
    );
    _expect(
      css.contains('body[data-accent="${accent.key}"]'),
      'Accent has no CSS token block: ${accent.key}',
      failures,
    );
    _expect(
      css.contains('--accent: ${accent.value}'),
      'Accent value is missing or changed: ${accent.key} ${accent.value}',
      failures,
    );
    final selector = 'body[data-accent="${accent.key}"]';
    final selectorStart = css.indexOf(selector);
    if (selectorStart != -1) {
      final blockStart = css.indexOf('{', selectorStart);
      final blockEnd = css.indexOf('}', blockStart);
      final block = css.substring(blockStart, blockEnd);
      _expect(
        block.contains('--on-accent: ${_expectedOnAccents[accent.key]}'),
        'On-accent ink is missing or changed: ${accent.key}',
        failures,
      );
      final contrast = _contrastRatio(
        accent.value,
        _expectedOnAccents[accent.key]!,
      );
      _expect(
        contrast >= 4.5,
        '${accent.key} on-accent contrast is ${contrast.toStringAsFixed(2)}:1; '
        'expected at least 4.5:1.',
        failures,
      );
    }
  }

  _checkSurfaceBlock(':root', _lightSurfaces, css, failures);
  _checkSurfaceBlock('body[data-theme="dark"]', _darkSurfaces, css, failures);

  for (final marker in <String>[
    'data-set-theme="light"',
    'data-set-theme="dark"',
    'data-set-viewport="desktop"',
    'data-set-viewport="mobile"',
    'data-toggle-motion',
    'prefers-reduced-motion: reduce',
    'body[data-motion="reduced"]',
    '1280 × 800',
    '412 × 892',
  ]) {
    _expect(
      allSource.contains(marker),
      'Required preview capability is missing: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'watchRichConversationMessages',
    'queueReply(',
    'HermesConversationMessage',
  ]) {
    _expect(
      hermesChatSurface.contains(marker),
      'Rich Hermes chat surface is missing runtime behavior: $marker',
      failures,
    );
  }
  failures.addAll(
    checkHermesStatusDesignContract(<String, String>{
      hermesChatScopeFile.path: hermesChatScope,
      hermesChatSurfaceFile.path: hermesChatSurface,
    }),
  );
  failures.addAll(
    checkHermesControlsDesignContract(<String, String>{
      hermesChatSurfaceFile.path: hermesChatSurface,
      hermesNativeControlsFile.path: hermesNativeControlsFile
          .readAsStringSync(),
      hermesRichContentFile.path: hermesRichContent,
      hermesPromptCardFile.path: hermesPromptCard,
      hermesChatInputFile.path: hermesChatInput,
      hermesCommandHelpFile.path: hermesCommandHelp,
    }),
  );
  // The transcript moved out of `hermes_chat_input.dart` into
  // `hermes_message_history.dart`; the composer keeps only the reply banner.
  // Same markers, same strength, re-pointed at the file that now owns them.
  for (final marker in <String>['hermesCancelReplyAction']) {
    _expect(
      hermesChatInput.contains(marker),
      'Rich Hermes composer is missing runtime behavior: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'SelectionArea(',
    'hermes-reply-preview-',
    r'hermes-reaction-${reaction.actor.name}',
  ]) {
    _expect(
      hermesMessageHistory.contains(marker),
      'Rich Hermes transcript is missing runtime behavior: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'HermesTextFormat.plain',
    'HermesTextFormat.markdown',
    'MessageTextRichContentPolicy.textOnly',
    'selectionOwnedByAncestor: true',
  ]) {
    _expect(
      hermesRichContent.contains(marker),
      'Rich Hermes content policy is missing: $marker',
      failures,
    );
  }

  // Match the list entries (trailing comma), not the `const` constructor
  // declarations, so this pins tile order rather than class order.
  final selfHostedIndex = apiKeysSection.indexOf('_SelfHostedEndpointsTile(),');
  final hermesIndex = apiKeysSection.indexOf('_HermesTile(),');
  _expect(
    selfHostedIndex >= 0 && hermesIndex > selfHostedIndex,
    'Hermes must remain the tile directly after Self-Hosted Models.',
    failures,
  );
  _expect(
    !chatSection.contains('_HermesTile'),
    'Hermes tile must no longer live in the Chat section.',
    failures,
  );
  for (final marker in <String>[
    'SettingsScaffold(',
    'HermesEnrollmentPanel(',
    'HermesGatewaySection(',
    'buildHermesGatewayLabels(',
    "ValueKey('hermes-refresh-agents')",
  ]) {
    _expect(
      hermesManagementScreen.contains(marker),
      'Hermes management screen is missing runtime behavior: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'buildHermesCliCommands(',
    "ValueKey('hermes-close-setup')",
  ]) {
    _expect(
      hermesEnrollmentPanel.contains(marker),
      'Hermes enrollment panel is missing runtime behavior: $marker',
      failures,
    );
  }
  _expect(
    hermesCommandBlockFile.readAsStringSync().contains(
      'SingleChildScrollView(',
    ),
    'Hermes command block is missing horizontal command scrolling.',
    failures,
  );
  for (final marker in <String>[
    'gateway.recoveryBlocked',
    'onRevokeGateway',
    'HermesTopologyFreshness.lastKnownRemote',
  ]) {
    _expect(
      hermesGatewaySection.contains(marker),
      'Hermes gateway section is missing runtime behavior: $marker',
      failures,
    );
  }
  _expect(
    !hermesDialogs.contains('showHermesChannelNameDialog') &&
        !hermesGatewaySection.contains('class _ChannelRow'),
    'Hermes settings must not restore the removed channel-list controls.',
    failures,
  );
  for (final source in <String>[
    hermesManagementScreen,
    hermesEnrollmentPanel,
    hermesGatewaySection,
    hermesDialogs,
  ]) {
    _expectAbsent(
      source,
      RegExp(r'''import\s+['"][^'"]*(?:lib/)?services/'''),
      'Hermes presentation must not import service-layer code.',
      failures,
    );
  }
  for (final marker in <String>[
    '"hermesArchiveChannelMessage": "You cannot send in this channel until it is restored. Saved messages stay on this device. Nothing is deleted."',
    '"hermesDeleteChannelMessage": "This deletes the channel and its remaining relay-held messages. Copies saved on this device, other devices, or the Hermes computer are not deleted. You cannot use this channel again."',
    '"hermesRevokeAgentMessage": "This disconnects the agent from the relay and deletes all its relay channels and relay-held messages. Saved local copies and files on the Hermes computer are not deleted. A new enrollment is required to connect again."',
    '"hermesDeleteChatTitle": "Delete this chat?"',
    '"agentDeleteChatMessage": "It is removed from this phone and from the UnboundChat server. Your server keeps its own history."',
  ]) {
    _expect(
      englishArb.contains(marker),
      'Hermes ownership copy is missing or changed.',
      failures,
    );
  }

  _checkLocalReferences(html, cssSource, designRoot, failures);
  _checkSvgReferences(html, failures);
  _checkIconButtonLabels(html, failures);

  _expect(
    RegExp(r'\.\./assets/icons/logo\.png').allMatches(html).length >= 3,
    'Existing app mockups must keep using the real checked-in raster logo.',
    failures,
  );
  _expect(
    html.contains('class="onboarding-logo" src="../assets/icons/logo.svg"'),
    'Onboarding must use the complete vector UnboundChat logo.',
    failures,
  );
  _expect(
    html.contains(
      'class="brand-mark vector-brand-mark"><img src="../assets/icons/logo.svg"',
    ),
    'The design review chrome must use the same transparent vector mark.',
    failures,
  );
  _expectAbsent(
    vectorLogo,
    RegExp(r'<image\b', caseSensitive: false),
    'The vector logo must not embed a raster image.',
    failures,
  );
  _expectAbsent(
    vectorLogo,
    RegExp(r'<(?:filter|fe[A-Z][^\s>]*)\b', caseSensitive: false),
    'The canonical vector logo must remain filter-free for Flutter.',
    failures,
  );
  _expectAbsent(
    vectorLogo,
    RegExp(
      r'<rect\b(?=[^>]*\bwidth="1024")(?=[^>]*\bheight="1024")[^>]*>',
      caseSensitive: false,
    ),
    'The canonical vector logo must not contain a full-canvas background.',
    failures,
  );
  for (final marker in <String>[
    'viewBox="0 0 1024 1024"',
    'id="logo-artwork" transform="translate(15 -70)"',
    'id="pixel-cyan-geometry"',
    'id="pixel-blue-geometry"',
    'id="logo-pixel-outline"',
    'stroke="#0d67bb" stroke-width="12"',
    'id="logo-glow"',
    'id="logo-bubble"',
    'id="logo-pixels"',
  ]) {
    _expect(
      vectorLogo.contains(marker),
      'Vector logo is missing a required layer: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'assets/icons/logo.svg',
    'class UnboundLogo extends StatelessWidget',
    'required this.dimension',
    'this.semanticLabel',
    'fit: BoxFit.contain',
    'excludeFromSemantics: true',
  ]) {
    final source = marker == 'assets/icons/logo.svg' ? pubspec : unboundLogo;
    _expect(
      source.contains(marker),
      'Runtime Open mark integration is missing: $marker',
      failures,
    );
  }
  _expect(
    RegExp(r'AnimatedUbLogo\(\s*dimension: 48').hasMatch(conversationsHead),
    'The conversations header must render the Open mark in a 48px slot.',
    failures,
  );
  _expectAbsent(
    conversationsHead,
    RegExp(r'assets/icons/logo\.png'),
    'The conversations header must not use the raster logo.',
    failures,
  );
  _expectAbsent(
    onboardingIllustrations,
    RegExp(r'''Text\(\s*['"]U['"]'''),
    'Onboarding must not restore the placeholder U tile.',
    failures,
  );
  for (final marker in <String>[
    'l10n.onboardingBenefitAgent',
    'l10n.onboardingBenefitEncrypted',
    'l10n.onboardingBenefitApiKey',
    'l10n.onboardingNoAccountRequired',
    'alignment: WrapAlignment.center,',
  ]) {
    _expect(
      onboardingScreen.contains(marker),
      'Onboarding screen is missing retained hierarchy: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    '"welcomeToUnboundChat": "Welcome to Unbound"',
    '"onboardingHeroWelcome": "Your AI.\\nYour boundaries."',
    '"onboardingHeroWelcomeAccent": "Your boundaries."',
    '"onboardingBenefitAgent": "Your agent, in your pocket"',
    '"onboardingBenefitEncrypted": "End-to-end encrypted, on your server"',
    '"onboardingBenefitApiKey": "Or chat with your own API key"',
    '"onboardingNoAccountRequired": "No account required to begin."',
  ]) {
    _expect(
      englishArb.contains(marker),
      'English onboarding hierarchy is missing: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'onboarding-logo-pulse',
    'onboarding-orbit',
    'body[data-motion="reduced"] .onboarding-logo',
    'Open mark · onboarding · agent states',
    'Open mark, onboarding, and three agent states are retained.',
    'Retained direction',
    'Rejected references',
  ]) {
    _expect(
      allSource.contains(marker),
      'Candidate 07 onboarding/review marker is missing: $marker',
      failures,
    );
  }

  for (final marker in <String>[
    'this.showOverview = true',
    'if (widget.showOverview)',
    'class AgentRunOverview extends ConsumerWidget',
    'tone: AgentWorkbenchTone.neutral',
    'AgentRunProgressMode.resolve(',
    'AgentRunProgressBar(',
    'agentRunNeedsUser(state)',
    'minimumSize: const Size(0, 44)',
  ]) {
    _expect(
      agentRunTimeline.contains(marker),
      'Retained agent overview is missing runtime behavior: $marker',
      failures,
    );
  }
  for (final marker in <String>[
    'AgentRunOverview(',
    'showOverview: false',
    'tone: AgentWorkbenchTone.neutral',
    'outlineTone: needsYou ? AgentWorkbenchTone.attention : null',
    'ScenarioKeys.chatAgentRunChip',
    'safeAgentPostMortemDetail(',
    'minimumSize: const Size(0, 44)',
  ]) {
    _expect(
      chatAgentRunCard.contains(marker),
      'Chat agent workbench is missing retained behavior: $marker',
      failures,
    );
  }
  _expect(
    RegExp(r'showOverview:\s*false').allMatches(chatAgentRunCard).length >= 2,
    'Live and terminal chat timelines must both suppress duplicate overviews.',
    failures,
  );

  final permissionRow = _between(
    timelineActionRows,
    'class AgentPermissionRequestRow',
    '\nclass AgentExternalActionDraftRow',
  );
  for (final marker in <String>[
    'PermissionRequestCard(',
    'tone: AgentWorkbenchTone.attention',
    '_categoryLabel(l10n, request.category)',
    'ScenarioKeys.agentPermissionAllowButtonPrefix',
    'ScenarioKeys.agentPermissionDenyButtonPrefix',
    'PermissionRequestActionStyle.primary',
    'PermissionRequestActionStyle.danger',
    'allowOnceForRun',
    'denyForRun',
  ]) {
    _expect(
      permissionRow.contains(marker),
      'Permission row is missing retained behavior: $marker',
      failures,
    );
  }
  _expect(
    runtimeChildPermissions.contains('AgentPermissionRequestRow(') &&
        runtimeChildPermissions.contains('runId: child.run!.id') &&
        runtimeChildPermissions.contains('resolveDelegatedRequest('),
    'Delegated approvals must reuse the approval pattern and address the child.',
    failures,
  );
  // Two actions (allow for this task, deny) plus, only for Semi-autonomous
  // SSH approvals, the per-chat trust action.
  _expect(
    RegExp(r'PermissionRequestAction\(').allMatches(permissionRow).length ==
            3 &&
        permissionRow.contains("'agent.permission.ssh.allowForChat'") &&
        permissionRow.contains('allowSshTargetForChat('),
    'Permission row must expose allow and deny, plus only the SSH per-chat '
    'trust action.',
    failures,
  );
  for (final marker in <String>[
    'constraints.maxWidth < 480',
    'MediaQuery.textScalerOf(context).scale(1) >= 1.3',
    'FilledButton.icon(',
    'OutlinedButton.icon(',
  ]) {
    _expect(
      permissionRequestCard.contains(marker),
      'Permission card is missing retained behavior: $marker',
      failures,
    );
  }
  _expect(
    RegExp(
          r'minimumSize:\s*const Size\(0, 44\)',
        ).allMatches(permissionRequestCard).length ==
        2,
    'Both permission action styles must retain 44 logical-pixel targets.',
    failures,
  );
  for (final marker in <String>[
    'safeAgentPostMortemDetail(widget.details)',
    'int maxChars = 240',
    'minimumSize: const Size(0, 44)',
  ]) {
    _expect(
      agentRunPostMortem.contains(marker),
      'Agent failure recovery is missing retained behavior: $marker',
      failures,
    );
  }
  _expectAbsent(
    html,
    RegExp(r'>\s*Gallery\s*<', caseSensitive: false),
    'Preview must not invent a global Gallery destination.',
    failures,
  );
  _expect(
    RegExp(r'class="model-selector"').allMatches(html).length == 2,
    'Each chat template must have exactly one app-bar model selector.',
    failures,
  );
  _expectAbsent(
    html,
    RegExp(r'class="[^"]*\bmodel-chip\b'),
    'Composer must not duplicate model selection.',
    failures,
  );
  for (final capability in <String>[
    'aria-label="Deep Research"',
    'aria-label="Agent Mode"',
    'aria-label="Voice input"',
    'data-template="chats-home"',
    'data-template="settings"',
    '186 models',
    'AI API Keys',
    'Security &amp; Privacy',
    'Danger Zone',
  ]) {
    _expect(
      html.contains(capability),
      'Current-product template capability is missing: $capability',
      failures,
    );
  }

  final conversationFixture = _between(js, 'const conversations = [', '\n  ];');
  final modelFixture = _between(js, 'const models = [', '\n  ];');
  _expect(
    RegExp(r'\{ icon:').allMatches(conversationFixture).length == 27,
    'Chats stress fixture must contain exactly 27 conversations.',
    failures,
  );
  _expect(
    RegExp(r'\{ provider:').allMatches(modelFixture).length >= 30,
    'Model stress fixture must contain at least 30 representative rows.',
    failures,
  );

  _expect(
    readme.contains('Open Rail — approved direction'),
    'README must expose the current approval status.',
    failures,
  );
  _expect(
    readme.contains('## Implemented runtime patterns') &&
        RegExp(
          r'does not change the Open Rail\s+surface\s+inventory',
        ).hasMatch(readme),
    'README must describe the Hermes runtime record without changing the Open Rail surface inventory.',
    failures,
  );
  _expect(
    RegExp(
      r'historical app\s+screenshots\s+were not\s+used',
      caseSensitive: false,
    ).hasMatch(readme),
    'README must preserve the current-code-only evidence rule.',
    failures,
  );
  _expect(
    readme.contains('dart run tool/check_design_preview.dart'),
    'README must document this validation command.',
    failures,
  );
  for (final marker in <String>[
    'Derive templates from the latest source',
    'Open Rail',
    'AnimatedUbLogo',
    'canonical `logo.svg` artwork transparent',
    'Open mark is the only retained version',
    'optical-alignment transform',
    'filter-free outline layers',
    '12-unit dark-blue',
    'Open Rail redesign program.md',
    'assets/icons/logo.svg',
    'assets/icons/logo.png',
    '20–30 conversations',
    '44 logical pixels',
  ]) {
    _expect(
      designGuidance.contains(marker),
      'docs/agents/design.md is missing design-system guidance: $marker',
      failures,
    );
  }

  _finish(failures);
}

String _between(String source, String start, String end) {
  final startIndex = source.indexOf(start);
  if (startIndex == -1) return '';
  final contentStart = startIndex + start.length;
  final endIndex = source.indexOf(end, contentStart);
  if (endIndex == -1) return source.substring(contentStart);
  return source.substring(contentStart, endIndex);
}

void _checkSurfaceBlock(
  String selector,
  Map<String, String> expected,
  String css,
  List<String> failures,
) {
  final selectorStart = css.indexOf(selector);
  if (selectorStart == -1) {
    failures.add('Missing surface token block: $selector');
    return;
  }
  final blockStart = css.indexOf('{', selectorStart);
  final blockEnd = css.indexOf('}', blockStart);
  if (blockStart == -1 || blockEnd == -1) {
    failures.add('Malformed surface token block: $selector');
    return;
  }
  final block = css.substring(blockStart, blockEnd);
  for (final token in expected.entries) {
    _expect(
      block.contains('${token.key}: ${token.value}'),
      '$selector must define ${token.key}: ${token.value}',
      failures,
    );
  }
}

void _checkLocalReferences(
  String html,
  String css,
  Directory designRoot,
  List<String> failures,
) {
  final htmlReferences = RegExp(
    r'(?:href|src)="([^"#][^"]*)"',
  ).allMatches(html).map((match) => match.group(1)!);
  final cssReferences = RegExp(
    r'''url\(["']?([^"')]+)''',
  ).allMatches(css).map((match) => match.group(1)!);

  for (final reference in {...htmlReferences, ...cssReferences}) {
    if (reference.startsWith('data:')) continue;
    final path = reference.split(RegExp(r'[?#]')).first;
    final target = File('${designRoot.path}/$path');
    _expect(
      target.existsSync(),
      'Broken local preview reference: $reference',
      failures,
    );
  }
}

void _checkSvgReferences(String html, List<String> failures) {
  final ids = RegExp(
    r'\bid="([^"]+)"',
  ).allMatches(html).map((match) => match.group(1)!).toList();
  final duplicateIds = <String>{};
  final seenIds = <String>{};
  for (final id in ids) {
    if (!seenIds.add(id)) duplicateIds.add(id);
  }
  if (duplicateIds.isNotEmpty) {
    failures.add('Duplicate HTML ids: ${duplicateIds.join(', ')}');
  }

  final referencedIds = RegExp(
    r'<use href="#([^"]+)"',
  ).allMatches(html).map((match) => match.group(1)!).toSet();
  final missing = referencedIds.difference(seenIds);
  if (missing.isNotEmpty) {
    failures.add('SVG references missing a symbol id: ${missing.join(', ')}');
  }
}

void _checkIconButtonLabels(String html, List<String> failures) {
  final iconButtons = RegExp(
    r'<button\b(?=[^>]*class="[^"]*\bicon-button\b)[^>]*>',
  ).allMatches(html);
  final unlabeled = iconButtons
      .map((match) => match.group(0)!)
      .where((button) => !button.contains('aria-label='))
      .toList();
  if (unlabeled.isNotEmpty) {
    failures.add(
      '${unlabeled.length} icon-only button(s) are missing aria-label.',
    );
  }
}

void _expectSet(
  String label,
  Set<String> expected,
  Set<String> actual,
  List<String> failures,
) {
  final missing = expected.difference(actual);
  final unexpected = actual.difference(expected);
  if (missing.isNotEmpty) {
    failures.add('Missing $label: ${missing.join(', ')}');
  }
  if (unexpected.isNotEmpty) {
    failures.add('Unexpected $label: ${unexpected.join(', ')}');
  }
}

void _expect(bool condition, String message, List<String> failures) {
  if (!condition) failures.add(message);
}

void _expectAbsent(
  String source,
  RegExp pattern,
  String message,
  List<String> failures,
) {
  if (pattern.hasMatch(source)) failures.add(message);
}

double _contrastRatio(String first, String second) {
  final firstLuminance = _relativeLuminance(first);
  final secondLuminance = _relativeLuminance(second);
  final lighter = firstLuminance > secondLuminance
      ? firstLuminance
      : secondLuminance;
  final darker = firstLuminance > secondLuminance
      ? secondLuminance
      : firstLuminance;
  return (lighter + 0.05) / (darker + 0.05);
}

double _relativeLuminance(String hex) {
  final value = hex.replaceFirst('#', '');
  final channels = <double>[
    int.parse(value.substring(0, 2), radix: 16) / 255,
    int.parse(value.substring(2, 4), radix: 16) / 255,
    int.parse(value.substring(4, 6), radix: 16) / 255,
  ];
  final linear = channels
      .map(
        (channel) => channel <= 0.04045
            ? channel / 12.92
            : math.pow((channel + 0.055) / 1.055, 2.4).toDouble(),
      )
      .toList();
  return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2];
}

Never _finish(List<String> failures) {
  if (failures.isEmpty) {
    stdout.writeln(
      'Design preview check passed: '
      '${_expectedPages.length} pages, '
      '${_expectedTemplates.length} templates, '
      '${_expectedAccents.length} accents, '
      'Open mark only, local-only assets.',
    );
    exit(0);
  }

  stderr.writeln('Design preview check failed:');
  for (final failure in failures) {
    stderr.writeln('  - $failure');
  }
  exit(1);
}

/// The library source plus every file named by its `part '...';` directives.
String _readLibraryWithParts(File library) {
  final source = library.readAsStringSync();
  final parts = RegExp(r"^part '([^']+)';", multiLine: true)
      .allMatches(source)
      .map((match) => File('${library.parent.path}/${match.group(1)}'))
      .where((file) => file.existsSync())
      .map((file) => file.readAsStringSync());
  return [source, ...parts].join('\n');
}

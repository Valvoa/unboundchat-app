// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:test/test.dart';

import '../../../tool/check_hermes_design_contract.dart';

void main() {
  test(
    'Hermes kernel has no AI, cloud sync, network, or logging dependency',
    () {
      final files =
          Directory('lib/features/hermes')
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.dart'))
              .toList()
            ..sort((a, b) => a.path.compareTo(b.path));
      expect(files, isNotEmpty);

      const forbiddenSource = [
        'features/agent/',
        'features/models/',
        'services/api/',
        'services/chat/',
        'services/sync/',
        'services/tools/',
        'budget_provider.dart',
        'supabase_flutter',
        'package:dio/',
        'dart:io',
        'AppLogger',
      ];
      for (final file in files) {
        final source = file.readAsStringSync();
        for (final forbidden in forbiddenSource) {
          expect(
            source,
            isNot(contains(forbidden)),
            reason: '${file.path} must keep $forbidden outside the kernel',
          );
        }

        final localImports = RegExp(
          r"^import '([^']+)'",
          multiLine: true,
        ).allMatches(source);
        for (final match in localImports) {
          final path = match.group(1)!;
          if (!path.startsWith('.')) continue;
          final dependency = File.fromUri(file.absolute.uri.resolve(path));
          if (!dependency.path.contains('/core/')) continue;
          expect(
            dependency.readAsStringSync(),
            isNot(contains('features/agent/')),
            reason:
                '${file.path} must not reach Agent through ${dependency.path}',
          );
        }
      }
    },
  );

  test('routing depends on the small repository interface provider', () {
    final provider = File(
      'lib/features/hermes/hermes_messenger_provider.dart',
    ).readAsStringSync();
    expect(provider, contains('Provider<HermesMessengerRepository>'));

    final sender = File(
      'lib/features/chat/presentation/controllers/chat_sender.dart',
    ).readAsStringSync();
    expect(sender, contains('hermesMessengerRepositoryProvider'));
    expect(sender, isNot(contains('DriftHermesMessengerRepository')));
  });

  test(
    'Hermes outbox is claimed, fenced, and projected through the feature seam',
    () {
      final interface = File(
        'lib/features/hermes/hermes_messenger.dart',
      ).readAsStringSync();
      for (final member in [
        'watchConversationDelivery',
        'watchAutomaticOutboxGatewayIds',
        'applyTopologySnapshot',
        'claimEligibleOutboxAttempts',
        'finishOutboxAttempt',
        'recoverInterruptedOutbox',
        'retryMessage',
        'cancelMessage',
        'sendMessageAgainAsNew',
      ]) {
        expect(interface, contains(member));
      }

      final store = File(
        'lib/features/hermes/store/hermes_outbox_store.dart',
      ).readAsStringSync();
      expect(store, contains('final class HermesOutboxStore'));
      expect(store, isNot(contains('DriftHermesMessengerRepository')));
      expect(store, contains('AppDatabase get _db => _context.db'));
      expect(store, contains('item.attemptFence != fence.attemptFence'));
      expect(store, contains('item.retryCount != fence.retryCount'));
      expect(store, contains('attemptFence: Value(item.attemptFence + 1)'));
      expect(store, contains('_accountAuthority.terminal'));
      final repository = [
        'lib/features/hermes/drift_hermes_messenger_repository.dart',
        'lib/features/hermes/drift_hermes_outbox.dart',
      ].map((path) => File(path).readAsStringSync()).join('\n');
      for (final member in [
        'claimEligibleOutboxAttempts',
        'finishOutboxAttempt',
        'releaseUnsentOutboxAttempt',
        'resumeWaitingOutbox',
        'recoverInterruptedOutbox',
      ]) {
        expect(repository, contains('_outboxStore.$member('));
      }

      final session = File(
        'lib/services/hermes/relay_session/src/hermes_outbox_pump.dart',
      ).readAsStringSync();
      expect(session, contains('claimEligibleOutboxAttempts'));
      expect(session, contains('_finishLoggedOutboxAttempt'));
      final settlement = File(
        'lib/services/hermes/hermes_relay_outbox_trace.dart',
      ).readAsStringSync();
      expect(settlement, contains('_repository.finishOutboxAttempt'));
      expect(settlement, contains('HermesOutboxTrace.current?.record'));
      final trace = File(
        'lib/services/hermes/relay_session/src/hermes_outbox_trace.dart',
      ).readAsStringSync();
      expect(trace, contains('final class HermesOutboxTrace'));
      expect(trace, contains('Zone.current[outboxTraceKey]'));
      expect(trace, isNot(contains("part of '")));
      expect(session, contains('_activeOutboxRowSends'));
      expect(session, isNot(contains('_activeChannelSends')));
      expect(session, isNot(contains('pendingItems')));

      final screen = File(
        'lib/features/chat/presentation/screens/chat_screen_surfaces.dart',
      ).readAsStringSync();
      expect(screen, contains('watchConversationDelivery'));
      expect(screen, isNot(contains('services/hermes/')));
    },
  );

  test('presentation uses the kind-aware conversation command seam', () {
    final seam = File(
      'lib/features/chat/domain/conversation_commands.dart',
    ).readAsStringSync();
    expect(seam, contains('abstract interface class ConversationCommands'));
    expect(seam, contains('KindAwareConversationCommands'));
    expect(seam, contains('HermesMessengerRepository'));

    final providers = File(
      'lib/features/chat/presentation/providers/chat_providers.dart',
    ).readAsStringSync();
    expect(providers, contains('Provider<ConversationCommands>'));
    expect(providers, contains('localRepository: () => ref.read('));
    expect(providers, contains('hermesRepository: () => ref.read('));

    final presentationFiles = Directory('lib/features')
        .listSync(recursive: true)
        .whereType<File>()
        .where(
          (file) =>
              file.path.contains('/presentation/') &&
              file.path.endsWith('.dart'),
        );
    for (final file in presentationFiles) {
      final source = file.readAsStringSync();
      for (final genericMutation in [
        '.markAsRead(',
        '.updateTitle(',
        '.deleteConversation(',
      ]) {
        expect(
          source,
          isNot(contains(genericMutation)),
          reason: '${file.path} must route $genericMutation through commands',
        );
      }
    }
  });

  test('Hermes screen branches before local chat machinery is mounted', () {
    final screen = [
      'lib/features/chat/presentation/screens/chat_screen.dart',
      'lib/features/chat/presentation/screens/chat_screen_surfaces.dart',
    ].map((path) => File(path).readAsStringSync()).join('\n');
    expect(
      screen,
      contains('tables.ConversationKind.local => _buildLocalChat()'),
    );
    expect(
      screen,
      contains('tables.ConversationKind.hermesRelay => _HermesChatScreen('),
    );
    expect(screen, contains('liveConversationProvider(id)'));
    expect(screen, contains('loading: () =>'));
    expect(screen, contains('_RestrictedConversationSurface('));
    expect(screen, contains('HermesMessageHistory('));
    expect(screen, contains('HermesChatInput('));

    final providers = File(
      'lib/features/chat/presentation/providers/chat_providers.dart',
    ).readAsStringSync();
    final liveProvider = providers.substring(
      providers.indexOf('final liveConversationProvider'),
      providers.indexOf(
        '/// Stream provider for conversations in a specific folder',
      ),
    );
    expect(liveProvider, contains('conversationRecordReaderProvider'));
    expect(liveProvider, isNot(contains('databaseProvider')));
    expect(liveProvider, isNot(contains('conversationRepositoryProvider')));
    expect(liveProvider, isNot(contains('syncServiceProvider')));
    expect(liveProvider, isNot(contains('syncQueueManagerProvider')));

    final readerProvider = File(
      'lib/features/chat/data/providers/conversation_record_reader_provider.dart',
    ).readAsStringSync();
    expect(readerProvider, contains('Provider<ConversationRecordReader>'));

    final composer = File(
      'lib/features/chat/presentation/widgets/hermes_chat_input.dart',
    ).readAsStringSync();
    // The transcript half now lives in its own file, re-exported by the
    // composer. Both halves stay behind the same forbidden-import rule, so
    // the extraction cannot smuggle a banned dependency into the Hermes
    // surface through the new file.
    final history = File(
      'lib/features/chat/presentation/widgets/hermes_message_history.dart',
    ).readAsStringSync();
    expect(composer, contains('class HermesChatInput'));
    expect(history, contains('class HermesMessageHistory'));
    final composerImports = RegExp(r"^import '.+';", multiLine: true)
        .allMatches('$composer\n$history')
        .map((match) => match.group(0)!)
        .join('\n');
    for (final forbiddenImport in [
      'models/',
      'agent/',
      'budget_provider.dart',
      'free_tier',
      'chat_streaming_service.dart',
      'file_picker',
      'attachment',
      'audio',
      'text_to_speech',
      'services/tools/',
    ]) {
      expect(
        composerImports,
        isNot(contains(forbiddenImport)),
        reason: 'Hermes composer surface must not import $forbiddenImport',
      );
    }
  });

  test('shared composer module carries no feature or service dependency', () {
    // The Hermes composer is allowed to import this module, so its neutral
    // file names must never become a back door for the banned surface above:
    // nothing here may reach into `features/` or `services/`.
    //
    // The full-screen image viewer is scanned on exactly the same terms: the
    // Hermes media bubble pushes it, so it is the same kind of shared pure
    // presentation and the same kind of potential back door.
    //
    // The in-app file previews are the same case again. Their Hermes-specific
    // half — the vault read, the temporary-file lease, the export actions —
    // lives beside the bubble in `features/chat/presentation/`; everything
    // under `media_preview/` takes bytes, rows or a path and must stay that
    // way, so the ban is enforced here rather than by convention.
    final files =
        [
            ...Directory(
              'lib/shared/widgets/composer',
            ).listSync(recursive: true).whereType<File>(),
            ...Directory(
              'lib/shared/widgets/media_preview',
            ).listSync(recursive: true).whereType<File>(),
            File('lib/shared/widgets/full_screen_image_view.dart'),
          ].where((file) => file.path.endsWith('.dart')).toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);
    expect(
      files.map((file) => file.path.replaceAll(r'\', '/')),
      contains('lib/shared/widgets/full_screen_image_view.dart'),
    );
    expect(
      files.map((file) => file.path.replaceAll(r'\', '/')),
      contains('lib/shared/widgets/media_preview/media_preview_kind.dart'),
    );

    for (final file in files) {
      final imports = RegExp(r"^import '.+';", multiLine: true)
          .allMatches(file.readAsStringSync())
          .map((match) => match.group(0)!)
          .join('\n');
      for (final forbiddenImport in ['features/', 'services/']) {
        expect(
          imports,
          isNot(contains(forbiddenImport)),
          reason: '${file.path} must not import $forbiddenImport',
        );
      }
      for (final forbiddenName in [
        'models/',
        'agent/',
        'free_tier',
        'file_picker',
        'attachment',
        'audio',
        'text_to_speech',
      ]) {
        expect(
          file.path.replaceAll(r'\', '/'),
          isNot(contains(forbiddenName)),
          reason:
              'shared composer file names must stay outside the Hermes '
              'forbidden-import paths ($forbiddenName)',
        );
      }
    }
  });

  test('Hermes rich presentation stays on the feature-owned seams', () {
    const scopePath =
        'lib/features/chat/presentation/controllers/hermes_chat_scope.dart';
    const surfacePath =
        'lib/features/chat/presentation/screens/chat_screen_surfaces.dart';
    final scope = File(scopePath).readAsStringSync();
    final surface = File(surfacePath).readAsStringSync();
    expect(
      checkHermesStatusDesignContract(<String, String>{
        scopePath: scope,
        surfacePath: surface,
      }),
      isEmpty,
    );
    expect(surface, contains('watchRichConversationMessages'));
    expect(surface, contains('queueReply('));
    expect(
      surface,
      isNot(contains('hermesConversationTransientStatusProvider')),
    );
    expect(surface, isNot(contains('services/hermes/')));

    final richContent = File(
      'lib/features/chat/presentation/widgets/hermes_rich_message_content.dart',
    ).readAsStringSync();
    expect(richContent, contains('HermesTextFormat.plain'));
    expect(richContent, contains('HermesTextFormat.markdown'));
    expect(richContent, contains('MessageTextRichContentPolicy.textOnly'));
    expect(richContent, contains('selectionOwnedByAncestor: true'));

    final textBubble = File(
      'lib/features/chat/presentation/widgets/bubbles/text_bubble.dart',
    ).readAsStringSync();
    expect(textBubble, contains('this.selectionOwnedByAncestor = false'));
    expect(
      textBubble,
      contains('this.richContentPolicy = MessageTextRichContentPolicy.full'),
    );
  });

  test(
    'conversation lists keep local agent decoration separate and render saved Hermes icons',
    () {
      for (final path in [
        'lib/features/chat/presentation/widgets/conversation_row.dart',
        'lib/features/chat/presentation/screens/search_screen.dart',
      ]) {
        final source = File(path).readAsStringSync();
        expect(
          source,
          contains('ConversationKind.hermesRelay'),
          reason: '$path must branch on Hermes before showing AI decoration',
        );
      }

      // The sidebar now delegates decoration to the mixed-engine shared row.
      final sidebar = File(
        'lib/features/chat/presentation/desktop/chat_sidebar.dart',
      ).readAsStringSync();
      expect(sidebar, contains('ProjectedConversationRow('));
      final projectedRow = File(
        'lib/features/chat/presentation/widgets/projected_conversation_row.dart',
      ).readAsStringSync();
      expect(projectedRow, contains('item.kind == ConversationKind.local'));
      expect(projectedRow, contains('raw: metadata?.emoji,'));
      expect(projectedRow, contains('metadata?.isAgentic == true'));

      final projectChats = File(
        'lib/features/projects/presentation/widgets/runtime_project_chats_tab.dart',
      ).readAsStringSync();
      expect(projectChats, matches(RegExp(r'(?<![\w])ConversationRow\(')));
      expect(projectChats, isNot(contains('class _ConversationRow')));
      expect(projectChats, contains('widgets/conversation_row.dart'));
      expect(projectChats, isNot(contains('ConversationAgentBadge(')));
      final sharedRow = File(
        'lib/features/chat/presentation/widgets/conversation_row.dart',
      ).readAsStringSync();
      expect(sharedRow, contains('if (!isHermes && conversation.isAgentic)'));

      final filters = File(
        'lib/features/chat/presentation/widgets/conversations_filter.dart',
      ).readAsStringSync();
      expect(filters, contains('ConversationKind.local'));
    },
  );

  test('non-local guards precede title, streaming, and retry work', () {
    final service = File(
      'lib/services/chat/chat_streaming_service.dart',
    ).readAsStringSync();
    final start = _between(
      service,
      'Future<StreamingSession?> startStreaming({',
      'Future<void> _cancelSession(',
    );
    final startGuard = start.indexOf('_admitActiveLocalConversation(');
    expect(startGuard, isNonNegative);
    expect(startGuard, lessThan(start.indexOf('budgetProvider.notifier')));
    final admission = File(
      'lib/services/chat/chat_streaming_service_admission.dart',
    ).readAsStringSync();
    expect(admission, contains('_isActiveLocalConversation('));
    expect(admission, contains('tables.ConversationKind.local'));

    final title = _between(
      service,
      'Future<void> triggerTitleGeneration({',
      'void triggerTitleGenerationAfterStream({',
    );
    final titleGuard = title.indexOf(
      'conversation.kind != tables.ConversationKind.local',
    );
    expect(titleGuard, isNonNegative);
    expect(
      titleGuard,
      lessThan(title.indexOf('titleGenerationServiceProvider')),
    );

    final fallback = _between(
      service,
      'Future<void> triggerFallbackTitle({',
      'Future<void> _updateFallbackTitle({',
    );
    expect(
      fallback,
      contains('conversation.kind != tables.ConversationKind.local'),
    );
    expect(
      fallback.indexOf('conversation.kind != tables.ConversationKind.local'),
      lessThan(fallback.indexOf('_updateFallbackTitle(')),
    );

    final retry = File(
      'lib/services/chat/chat_streaming_service_retry.dart',
    ).readAsStringSync();
    final retryGuard = retry.indexOf('_isActiveLocalConversation(');
    expect(retryGuard, isNonNegative);
    expect(retryGuard, lessThan(retry.indexOf('budgetProvider.notifier')));
  });

  test(
    'presentation has no concrete Hermes storage or transport dependency',
    () {
      final files = Directory('lib/features')
          .listSync(recursive: true)
          .whereType<File>()
          .where(
            (file) =>
                file.path.contains('/presentation/') &&
                file.path.endsWith('.dart'),
          );
      for (final file in files) {
        final source = file.readAsStringSync();
        for (final concrete in [
          'DriftHermesMessengerRepository',
          'HermesRelayClient',
          'HermesRelaySession',
        ]) {
          expect(
            source,
            isNot(contains(concrete)),
            reason: '${file.path} must not depend on $concrete',
          );
        }
      }
    },
  );

  test('app root keeps relay live and the sole resume hook nudges it', () {
    final app = File('lib/app.dart').readAsStringSync();
    expect(app, contains('ref.watch(hermesRelaySessionProvider)'));

    final homeShell = File('lib/home_shell_gate.dart').readAsStringSync();
    expect(homeShell, contains('relaySession.synchronizeNow()'));
    expect(homeShell, contains('ref.invalidate(hermesRelaySessionProvider)'));
    expect(
      'setOnResumeCallback'.allMatches(homeShell),
      hasLength(1),
      reason: 'HomeShellGate must remain the sole app resume callback owner',
    );
  });

  test(
    'auth departure boundary accepts retry intent but rejects runtime coupling',
    () {
      const approvedProtocolIntent = '''
bool _retryHermesCleanupOnNextRequest = false;
Future<void> delete({bool retryHermesCleanup = false}) async {
  final body = {
    if (retryHermesCleanup) 'retry_hermes_cleanup': true,
  };
}
''';
      expect(
        _authDepartureBoundaryViolations(
          approvedProtocolIntent,
          allowHermesRetryProtocol: true,
        ),
        isEmpty,
      );

      const directRuntimeCoupling = '''
import '../hermes/hermes_relay_session.dart';
final HermesRelaySession? session = null;
final HermesMessengerRepository? repository = null;
''';
      final authViolations = _authDepartureBoundaryViolations(
        directRuntimeCoupling,
        allowHermesRetryProtocol: true,
      );
      expect(
        authViolations,
        contains('Hermes import: ../hermes/hermes_relay_session.dart'),
      );
      expect(
        authViolations,
        contains('concrete dependency: HermesRelaySession'),
      );
      expect(
        authViolations,
        contains('concrete dependency: HermesMessengerRepository'),
      );

      expect(
        _authDepartureBoundaryViolations(
          'typedef HermesDeparture = Future<void> Function();',
          allowHermesRetryProtocol: false,
        ),
        contains('Hermes reference'),
      );
    },
  );

  test('auth departure stays generic and is wired before auth loss', () {
    final auth = File(
      'lib/services/sync/sync_auth_service.dart',
    ).readAsStringSync();

    final imports = RegExp(r'^import\s+[^;]+;', multiLine: true);
    const helpers = ['auth_session_evidence', 'bounded_auth_operation'];
    for (final helper in helpers) {
      expect(auth.split('\n'), contains("import 'auth/$helper.dart';"));
      final source = File(
        'lib/services/sync/auth/$helper.dart',
      ).readAsStringSync();
      expect(source, isNot(contains('part of ')));
      final facadeImports = imports
          .allMatches(source)
          .map((directive) => directive[0])
          .where((directive) => directive!.contains('sync_auth_service.dart'));
      expect(
        facadeImports,
        helper == 'bounded_auth_operation'
            ? ["import '../sync_auth_service.dart' show SyncAuthService;"]
            : isEmpty,
      );
    }

    final departure = File(
      'lib/services/sync/auth/auth_departure_service.dart',
    ).readAsStringSync();
    final coordinator = File(
      'lib/services/sync/auth_departure_coordinator.dart',
    ).readAsStringSync();
    expect(
      _authDepartureBoundaryViolations(auth, allowHermesRetryProtocol: true),
      isEmpty,
      reason: 'SyncAuthService must not own the Hermes runtime',
    );
    expect(
      _authDepartureBoundaryViolations(
        coordinator,
        allowHermesRetryProtocol: false,
      ),
      isEmpty,
      reason: 'AuthDepartureCoordinator must stay fully generic',
    );
    expect(
      auth,
      contains(
        'Future<void> Function(AuthDepartureLease?)? prepareAuthDeparture',
      ),
    );
    expect(
      auth,
      contains(
        'Future<AuthDepartureResumeHandle?> Function()?\n'
        '  _prepareReversibleAuthDeparture',
      ),
    );
    expect(
      auth,
      isNot(contains('Future<void> Function()? resumeAuthDeparture')),
    );
    expect(
      _authDepartureBoundaryViolations(
        departure,
        allowHermesRetryProtocol: false,
      ),
      isEmpty,
      reason: 'The departure helper seam must stay generic',
    );
    expect(
      _between(
        departure,
        'Future<void> prepareForAuthDeparture([AuthDepartureLease? lease])',
        'Future<void> resumeAuthDepartureIfIdentityRetained(',
      ),
      contains('if (_supabase.auth.currentUser == null) return;'),
    );

    final signIn = File(
      'lib/services/sync/auth/sync_sign_in_service.dart',
    ).readAsStringSync();

    final deletion = File(
      'lib/services/sync/auth/account_deletion_service.dart',
    ).readAsStringSync();

    expect(
      _authDepartureBoundaryViolations(
        deletion,
        allowHermesRetryProtocol: true,
      ),
      isEmpty,
      reason: 'Account deletion must not own the Hermes runtime',
    );

    final cloudAccount = File(
      'lib/services/sync/auth/cloud_account_state_service.dart',
    ).readAsStringSync();

    expect(
      _authDepartureBoundaryViolations(
        cloudAccount,
        allowHermesRetryProtocol: true,
      ),
      isEmpty,
      reason:
          'Cloud account handling must retain the facade departure boundary',
    );

    final guardedAuthWrites = <(String, String, String, String)>[
      (
        'Future<SyncAuthResult> signUpWithEmail({',
        '/// Sign in with email and password',
        '_supabase.auth.signUp(',
        '_prepareForReversibleAuthDeparture()',
      ),
      (
        'Future<SyncAuthResult> signInWithEmail({',
        '/// Sign in with Google',
        '_supabase.auth.signInWithPassword(',
        '_prepareForReversibleAuthDeparture()',
      ),
      (
        'Future<SyncAuthResult> signInWithGoogle() async {',
        '/// Desktop Google Sign-In',
        '_signInWithGoogleDesktop()',
        '_prepareForReversibleAuthDeparture()',
      ),
      (
        'Future<SyncAuthResult> signInWithApple() async {',
        '/// Generate a cryptographically-strong nonce',
        '_appleSignIn.identityToken(',
        '_prepareForReversibleAuthDeparture()',
      ),
      (
        'Future<void> signOut() async {',
        'static Future<void> resumeRemoteAccountDeletionForIntent(',
        '_clearLocalSyncData()',
        'prepareForAuthDeparture(transition)',
      ),
      (
        'Future<SyncAuthResult> _deleteAccount() async {',
        '\n}\n\nRemoteAccountDeletionPausedReason?',
        '_updateState(SyncAuthState.loading)',
        'prepareForAuthDeparture(transition)',
      ),
      (
        'Future<void> signOutAllDevices({',
        '/// Clear sync metadata in this service',
        '_clearLocalSyncData(isCurrent: authority?.isCurrent)',
        'prepareForAuthDeparture(transition)',
      ),
      (
        'Future<void> handleCloudAccountWipedWithinTransition({',
        '/// Get statistics about cloud data',
        '_clearLocalSyncData(isCurrent: valid)',
        'prepareForAuthDeparture(lease)',
      ),
    ];
    for (final (start, end, firstMutation, guardCall) in guardedAuthWrites) {
      final method = _between(
        start.contains('signInWith')
            ? signIn
            : start.contains('_deleteAccount')
            ? deletion
            : start.contains('handleCloudAccountWiped')
            ? cloudAccount
            : auth,
        start,
        end,
      );
      final guard = method.indexOf(guardCall);
      expect(guard, isNonNegative, reason: '$start must prepare departure');
      expect(
        method.indexOf(firstMutation),
        isNonNegative,
        reason: '$start must retain $firstMutation',
      );
      expect(
        guard,
        lessThan(method.indexOf(firstMutation)),
        reason: '$start must prepare before $firstMutation',
      );
    }

    final wipedEntry = _between(
      cloudAccount,
      'Future<void> handleCloudAccountWiped({',
      'Future<void> _handleCloudAccountWipedWithEvidence(',
    );
    // A read's authority is refused when stale before any evidence is taken,
    // and only evidence this entry created is closed by it.
    final refusal = wipedEntry.indexOf('throw const SyncAuthContextChanged()');
    expect(refusal, isNonNegative);
    expect(refusal, lessThan(wipedEntry.indexOf('_createEvidence()')));
    expect(
      wipedEntry,
      contains(
        'final owned = authority is CloudAccountEvidence ? null : '
        '_createEvidence()',
      ),
    );
    expect(
      wipedEntry,
      contains('await _handleCloudAccountWipedWithEvidence(evidence)'),
    );
    expect(wipedEntry, contains('await owned?.close()'));

    final tokenAuth = File(
      'lib/services/sync/auth/session_token_controller.dart',
    ).readAsStringSync();
    final revokedRecovery =
        _between(
          tokenAuth,
          'Future<void> handleRevokedSession({',
          '/// Check if an error indicates',
        ) +
        _between(
          auth,
          'Future<void> _runTokenRevocationTransition({',
          '/// Check if a zone/platform error is an unrecoverable',
        );
    final zoneRecovery = _between(
      auth,
      'static Future<void> handleZoneAuthError() async {',
      '/// Check if current user has an anonymous account',
    );
    expect(revokedRecovery, isNot(contains('prepareForAuthDeparture')));
    expect(zoneRecovery, isNot(contains('prepareForAuthDeparture')));

    final syncProviders = File(
      'lib/services/sync/sync_providers.dart',
    ).readAsStringSync();
    expect(syncProviders, contains('authDepartureCoordinatorProvider'));
    final prepareDeparture = _between(
      syncProviders,
      'prepareAuthDeparture: (lease) async {',
      'prepareReversibleAuthDeparture:',
    );
    final prepareReversibleDeparture = _between(
      syncProviders,
      'prepareReversibleAuthDeparture: () async {',
      'accountReplacementCoordinator:',
    );
    const previewClose = 'previews?.depart(account!)';
    final awaitedCalls = RegExp(r'\bawait\b[^\n]*');
    expect(prepareDeparture, contains(previewClose));
    expect(prepareDeparture, contains('await authDeparture.prepare(lease);'));
    expect(
      prepareDeparture.indexOf(previewClose),
      lessThan(prepareDeparture.indexOf('await authDeparture.prepare(lease);')),
    );
    expect(
      awaitedCalls.allMatches(prepareDeparture).map((match) => match.group(0)),
      ['await authDeparture.prepare(lease);'],
    );
    const preparePush = 'final push = authDeparture.prepareReversible();';
    expect(prepareReversibleDeparture, contains(previewClose));
    expect(prepareReversibleDeparture, contains(preparePush));
    expect(prepareReversibleDeparture, contains('await push;'));
    expect(
      prepareReversibleDeparture.indexOf(previewClose),
      lessThan(prepareReversibleDeparture.indexOf(preparePush)),
    );
    expect(
      prepareReversibleDeparture.indexOf(preparePush),
      lessThan(prepareReversibleDeparture.indexOf('await push;')),
    );
    expect(
      awaitedCalls
          .allMatches(prepareReversibleDeparture)
          .map((match) => match.group(0)),
      ['await push;'],
    );
    expect(
      prepareReversibleDeparture,
      contains(
        'final pushResume = await push;\n'
        '      if (close == null) return pushResume;\n'
        '      return _ResumePreviewDeparture(pushResume,',
      ),
    );
    expect(syncProviders, isNot(contains('authDeparture.resume')));
    expect(
      syncProviders,
      contains('accountReplacementCoordinator: authDeparture'),
    );

    final serializedDepartures = <(String, String, String)>[
      (
        'Future<void> signOut() async {',
        'static Future<void> resumeRemoteAccountDeletionForIntent(',
        'prepareForAuthDeparture(transition)',
      ),
      (
        'Future<SyncAuthResult> _deleteAccount() async {',
        '\n}\n\nRemoteAccountDeletionPausedReason?',
        'prepareForAuthDeparture(transition)',
      ),
      (
        'Future<void> signOutAllDevices({',
        '/// Clear sync metadata in this service',
        'prepareForAuthDeparture(transition)',
      ),
      (
        'Future<void> _handleCloudAccountWipedWithEvidence(',
        'Future<void> handleCloudAccountWipedWithinTransition({',
        'handleCloudAccountWipedWithinTransition(\n'
            '        evidence: evidence,\n'
            '        lease: transition,\n'
            '      )',
      ),
    ];
    for (final (start, end, guardCall) in serializedDepartures) {
      final method = _between(
        start.contains('_deleteAccount')
            ? deletion
            : start.contains('CloudAccountWiped')
            ? cloudAccount
            : auth,
        start,
        end,
      );
      const begin = 'final transition = await _beginAuthDeparture();';
      expect(method, contains(begin));
      expect(method, contains(guardCall));
      expect(
        method.indexOf(begin),
        lessThan(method.indexOf(guardCall)),
        reason: '$start must exclude sign-ins before push cleanup',
      );
    }

    final replacementWipe = _between(
      cloudAccount,
      'if (replacement != null && _replacementLeaseIsActive()) {',
      'final transition = await _beginAuthDeparture();',
    );
    expect(
      replacementWipe,
      contains(
        'await handleCloudAccountWipedWithinTransition(evidence: evidence);',
      ),
    );
    expect(auth, contains('prepareForAuthDeparture: prepareForAuthDeparture,'));
    expect(signIn, contains('await prepareForAuthDeparture();'));

    final completedSignIn = _between(
      signIn,
      'Future<SyncAuthResult> completeAuthenticatedSignIn(',
      '/// Distinguishes a missing profile',
    );
    expect(
      completedSignIn,
      contains('_handleCloudAccountWipedWithinTransition()'),
    );
    expect(completedSignIn, isNot(contains('await handleCloudAccountWiped()')));

    final departureRelayProviders = File(
      'lib/services/hermes/hermes_relay_providers.dart',
    ).readAsStringSync();
    expect(departureRelayProviders, contains('fence: _departureState.fence'));

    final syncService = File(
      'lib/services/sync/sync_service.dart',
    ).readAsStringSync();
    final normalWipe = _between(
      syncService,
      '_validateCloudAccountBeforeUpload(',
      '/// Perform full sync (push + pull)',
    );
    expect(normalWipe, contains('prepareForAuthDeparture()'));
    expect(normalWipe, contains('clearQueue()'));
    expect(
      normalWipe.indexOf('prepareForAuthDeparture()'),
      lessThan(normalWipe.indexOf('clearQueue()')),
    );

    final scheduler = File(
      'lib/services/sync/sync_scheduler.dart',
    ).readAsStringSync();
    expect('handleRevokedSession()'.allMatches(scheduler), hasLength(3));
    expect(scheduler, isNot(contains('await authService.signOut();')));

    final settings = File(
      'lib/features/settings/data/providers/settings_sync_controller.dart',
    ).readAsStringSync();
    final settingsWipe = _between(
      settings,
      'Future<SettingsWipeRemoteResult> wipeAllRemoteData({',
      'Future<bool> loadAttachmentSyncSetting()',
    );
    expect(settingsWipe, contains('prepareForAuthDeparture()'));
    expect(settingsWipe, contains('beginLocalAccountReset()'));
    expect(
      settingsWipe.indexOf('prepareForAuthDeparture()'),
      lessThan(settingsWipe.indexOf('beginLocalAccountReset()')),
    );
    expect(settingsWipe, contains('if (!forIdentityReset)'));
    expect(settingsWipe, contains('forIdentityReset: forIdentityReset'));

    final realtime = File(
      'lib/services/sync/sync_pipeline/realtime_subscription.dart',
    ).readAsStringSync();
    final realtimeWipe = _between(
      realtime,
      'Future<void> _handleAccountWipedFromRealtime(',
      '/// Unsubscribe from realtime updates',
    );
    expect(realtimeWipe, contains('prepareForAuthDeparture()'));
    expect(realtimeWipe, contains('clearQueue()'));
    expect(
      realtimeWipe.indexOf('prepareForAuthDeparture()'),
      lessThan(realtimeWipe.indexOf('clearQueue()')),
    );

    final relayProviders = File(
      'lib/services/hermes/hermes_relay_providers.dart',
    ).readAsStringSync();
    final departureBinding = _between(
      relayProviders,
      'final _hermesRelayDepartureBindingProvider',
      '/// Started live relay session',
    );
    expect(departureBinding, isNot(contains('networkStatusProvider')));
    expect(departureBinding, isNot(contains('isOnlineProvider')));
    expect(
      departureBinding,
      contains('final binding = _HermesRelayDepartureBinding('),
    );
    expect(
      departureBinding,
      contains('await binding.waitUntilReadyForSession()'),
    );
    expect(
      departureBinding.indexOf('final binding = _HermesRelayDepartureBinding('),
      lessThan(
        departureBinding.indexOf('await binding.waitUntilReadyForSession()'),
      ),
    );
    final liveSession = _between(
      relayProviders,
      'final hermesRelaySessionProvider',
      'final class _HermesRelayDepartureBinding',
    );
    final bindingReady = liveSession.indexOf(
      'final binding = await bindingFuture;',
    );
    final offline = liveSession.indexOf('if (!isOnline && !sendRequested)');
    final assign = liveSession.indexOf('ownedSession = session;');
    final publishToStopCallback = liveSession.indexOf(
      'binding.ownSession(sessionOwner, session)',
    );
    final start = liveSession.indexOf('await session.start(');
    expect(bindingReady, isNonNegative);
    expect(offline, isNonNegative);
    expect(bindingReady, lessThan(offline));
    expect(assign, isNonNegative);
    expect(start, isNonNegative);
    expect(assign, lessThan(start));
    expect(publishToStopCallback, isNonNegative);
    expect(publishToStopCallback, lessThan(start));
    expect(relayProviders, contains('departureCoordinator.bind('));
    expect(relayProviders, contains('preparationScope: _departureState'));
    expect(relayProviders, contains('resume: resume'));
    expect(relayProviders, contains('departureCoordinator.unbind('));
  });
}

String _between(String source, String startMarker, String endMarker) {
  final start = source.indexOf(startMarker);
  final end = source.indexOf(endMarker, start + startMarker.length);
  expect(start, isNonNegative, reason: 'missing $startMarker');
  expect(end, greaterThan(start), reason: 'missing $endMarker');
  return source.substring(start, end);
}

List<String> _authDepartureBoundaryViolations(
  String source, {
  required bool allowHermesRetryProtocol,
}) {
  final violations = <String>[];
  final imports = RegExp(
    r'''^\s*import\s+['"]([^'"]+)['"]''',
    multiLine: true,
  ).allMatches(source);
  for (final match in imports) {
    final path = match.group(1)!;
    if (path.toLowerCase().contains('hermes')) {
      violations.add('Hermes import: $path');
    }
  }

  final hermesIdentifiers = RegExp(
    r'\b(?:Drift)?Hermes[A-Za-z0-9_]*\b',
  ).allMatches(source).map((match) => match.group(0)!).toSet();
  for (final identifier in hermesIdentifiers) {
    if ([
      'Kernel',
      'Relay',
      'Repository',
      'Runtime',
      'Session',
    ].any(identifier.contains)) {
      violations.add('concrete dependency: $identifier');
    }
  }

  if (!allowHermesRetryProtocol && source.contains('Hermes')) {
    violations.add('Hermes reference');
  }
  return violations;
}

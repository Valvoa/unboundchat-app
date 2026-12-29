// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_capability_audit.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

void main() {
  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    test('$platform selects the native WebView engine', () async {
      final engine = createBrowserSessionEngine(platform: platform);
      expect(engine, isA<InAppWebViewBrowserSessionEngine>());
      await (engine as InAppWebViewBrowserSessionEngine).dispose();
    });
  }
  test('Linux selection stays on its separate engine', () {
    expect(
      createBrowserSessionEngine(platform: TargetPlatform.linux),
      isA<PlaywrightBrowserSessionEngine>(),
    );
  });

  group('AgentBrowserSessionService', () {
    late DateTime now;
    late _FakeBrowserSessionEngine engine;
    late AgentBrowserSessionService service;

    setUp(() {
      now = DateTime.utc(2026, 7, 1, 9);
      engine = _FakeBrowserSessionEngine(() => now);
      service = AgentBrowserSessionService(
        engine: engine,
        defaultTimeout: const Duration(milliseconds: 50),
        now: () => now,
      );
    });

    test('opens public URLs and stores only queryless safe metadata', () async {
      final result = await service.openUrl(
        runId: 7,
        url: 'https://example.com/report?token=private#secret',
      );

      expect(result.isSuccess, isTrue);
      expect(
        result.sessionId,
        matches(
          RegExp(
            r'^browser-session-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-'
            r'[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
      expect(engine.opened.single.query, 'token=private');
      expect(service.sessionsForRun(7), hasLength(1));

      final encoded = jsonEncode([
        result.toSafeMetadata(),
        service.sessionsForRun(7).single.toSafeMetadata(),
      ]);
      expect(encoded, contains('example.com'));
      expect(encoded, contains('/report'));
      expect(encoded, isNot(contains('token=private')));
      expect(encoded, isNot(contains('#secret')));
    });

    test('session access is restricted to the owning run', () async {
      final opened = await service.openUrl(
        runId: 7,
        url: 'https://example.com/private',
      );

      final ownSnapshot = await service.inspect(
        runId: 7,
        sessionId: opened.sessionId,
      );
      expect(ownSnapshot.sessionId, opened.sessionId);
      final ownDraft = service.createFillDraft(
        runId: 7,
        sessionId: opened.sessionId,
        fieldValues: const {'name': 'Private Name'},
      );

      Future<void> expectNotFound(String sessionId) async {
        await expectLater(
          service.inspect(runId: 8, sessionId: sessionId),
          throwsA(
            isA<BrowserSessionException>().having(
              (error) => error.errorType,
              'errorType',
              'browser_session_not_found',
            ),
          ),
        );
      }

      await expectNotFound(opened.sessionId);
      await expectNotFound('browser-session-does-not-exist');
      expect(
        () => service.createFillDraft(
          runId: 8,
          sessionId: opened.sessionId,
          fieldValues: const {'name': 'Attacker Value'},
        ),
        throwsA(
          isA<BrowserSessionException>().having(
            (error) => error.errorType,
            'errorType',
            'browser_session_not_found',
          ),
        ),
      );
      for (final draftId in [ownDraft.id, 'browser-draft-does-not-exist']) {
        await expectLater(
          service.applyFillDraft(runId: 8, draftId: draftId),
          throwsA(
            isA<BrowserSessionException>().having(
              (error) => error.errorType,
              'errorType',
              'browser_action_draft_not_found',
            ),
          ),
        );
      }
      expect(engine.lastInspectedSessionId, opened.sessionId);
      expect(engine.appliedFillValues, isEmpty);
    });

    test('rejects unsafe URL destinations before the engine runs', () async {
      for (final url in const [
        'file:///C:/Users/example/private.txt',
        'https://user:pass@example.com/',
        'http://localhost:8080/',
        'http://192.168.1.20/private',
        'ftp://example.com/file',
      ]) {
        final result = await service.openUrl(runId: 7, url: url);

        expect(result.status, BrowserNavigationStatus.blocked);
      }

      expect(engine.openCalls, 0);
      expect(service.sessionsForRun(7), isEmpty);
    });

    test(
      'inspects page text for tool use but safe metadata keeps counts only',
      () async {
        final opened = await service.openUrl(
          runId: 7,
          url: 'https://example.com/private?token=secret',
        );
        final snapshot = await service.inspect(
          runId: 7,
          sessionId: opened.sessionId,
        );

        expect(snapshot.toToolJson()['text'], contains('private page body'));

        final encoded = jsonEncode(snapshot.toSafeMetadata());
        expect(encoded, contains('snapshot_text_char_count'));
        expect(encoded, contains('element_count'));
        expect(encoded, isNot(contains('private page body')));
        expect(encoded, isNot(contains('secret')));
        expect(encoded, isNot(contains('Private page title')));
      },
    );

    test(
      'tracks browser navigation trail without leaking query data',
      () async {
        final opened = await service.openUrl(
          runId: 7,
          url: 'https://example.com/start?token=private',
        );

        final initialTrail = service.navigationTrail(
          runId: 7,
          sessionId: opened.sessionId,
        )!;
        expect(initialTrail.pageCount, 1);
        expect(initialTrail.sameDomainHopCount, 0);
        expect(initialTrail.rootHost, 'example.com');

        final followed = await service.followLink(
          runId: 7,
          sessionId: opened.sessionId,
          elementId: 'account-link',
        );

        expect(followed.isSuccess, isTrue);
        final nextTrail = service.navigationTrail(
          runId: 7,
          sessionId: opened.sessionId,
        )!;
        expect(nextTrail.pageCount, 2);
        expect(nextTrail.sameDomainHopCount, 1);
        expect(nextTrail.currentHost, 'example.com');

        final encoded = jsonEncode(nextTrail.toSafeMetadata());
        expect(encoded, contains('example.com'));
        expect(encoded, isNot(contains('token=private')));
      },
    );

    test(
      'inspects browser form fields through the engine abstraction',
      () async {
        final opened = await service.openUrl(
          runId: 7,
          url: 'https://example.com/form',
        );

        final forms = await service.inspectForms(
          runId: 7,
          sessionId: opened.sessionId,
          maxFields: 2,
        );

        expect(forms.fieldCount, 2);
        expect(forms.truncated, isTrue);
        expect(forms.fields.first.id, 'query');
        expect(forms.fields.first.required, isTrue);
        expect(forms.fields.first.currentValue, 'Existing Query');

        final encoded = jsonEncode(forms.toSafeMetadata());
        expect(encoded, contains('field_count'));
        expect(encoded, isNot(contains('Existing Query')));
        expect(encoded, isNot(contains('private@example.com')));
      },
    );

    test(
      'fill drafts retain values only in memory and safe metadata redacts',
      () async {
        final opened = await service.openUrl(
          runId: 7,
          url: 'https://example.com/form',
        );
        final draft = service.createFillDraft(
          runId: 7,
          sessionId: opened.sessionId,
          fieldValues: const {
            'email': 'private@example.com',
            'name': 'Private Name',
          },
          sensitiveFieldIds: const {'email'},
        );

        expect(draft.fieldValues['email'], 'private@example.com');
        final encodedDraft = jsonEncode(draft.toSafeMetadata());
        expect(encodedDraft, contains('field_count'));
        expect(encodedDraft, contains('sensitive_field_count'));
        expect(encodedDraft, isNot(contains('private@example.com')));
        expect(encodedDraft, isNot(contains('Private Name')));

        final blocked = await service.applyFillDraft(
          runId: 7,
          draftId: draft.id,
        );

        expect(blocked.status, BrowserNavigationStatus.blocked);
        expect(blocked.errorType, 'external_confirmation_required');
        expect(engine.appliedFillValues, isEmpty);

        final result = await service.applyFillDraft(
          runId: 7,
          draftId: draft.id,
          externalActionConfirmed: true,
        );

        expect(result.isSuccess, isTrue);
        expect(engine.appliedFillValues.single['email'], 'private@example.com');
      },
    );

    test('submit drafts require explicit external confirmation', () async {
      final opened = await service.openUrl(
        runId: 7,
        url: 'https://example.com/checkout',
      );
      final draft = service.createSubmitDraft(
        runId: 7,
        sessionId: opened.sessionId,
        targetElementId: 'submit-order',
        targetSummary: 'Submit private order',
        externalActionType: AgentExternalActionType.paymentSubmit,
        externalRiskLevel: AgentExternalActionRiskLevel.critical,
        formFieldCount: 3,
        sensitiveFormFieldCount: 1,
        currentValueCount: 2,
      );

      final encodedDraft = jsonEncode(draft.toSafeMetadata());
      expect(encodedDraft, contains('payment_submit'));
      expect(encodedDraft, contains('critical'));
      expect(encodedDraft, contains('form_field_count'));
      expect(encodedDraft, isNot(contains('Submit private order')));

      final blocked = await service.executeSubmitDraft(
        runId: 7,
        draftId: draft.id,
        externalActionConfirmed: false,
      );

      expect(blocked.status, BrowserNavigationStatus.blocked);
      expect(blocked.errorType, 'external_confirmation_required');
      expect(engine.submitCalls, 0);

      final submitted = await service.executeSubmitDraft(
        runId: 7,
        draftId: draft.id,
        externalActionConfirmed: true,
      );

      expect(submitted.isSuccess, isTrue);
      expect(engine.submitCalls, 1);
    });

    test('timeouts do not persist a half-open browser session', () async {
      engine.openDelay = const Duration(milliseconds: 200);

      final result = await service.openUrl(
        runId: 7,
        url: 'https://example.com/slow',
        timeout: const Duration(milliseconds: 10),
      );

      expect(result.status, BrowserNavigationStatus.timedOut);
      expect(result.timedOut, isTrue);
      expect(engine.closedSessionIds, [result.sessionId]);
      expect(service.sessionsForRun(7), isEmpty);
    });

    test('closeRunSessions closes engine sessions and clears drafts', () async {
      final opened = await service.openUrl(
        runId: 7,
        url: 'https://example.com/form',
      );
      final draft = service.createFillDraft(
        runId: 7,
        sessionId: opened.sessionId,
        fieldValues: const {'field': 'private value'},
      );

      await service.closeRunSessions(7);

      expect(engine.closedSessionIds, [opened.sessionId]);
      expect(service.sessionsForRun(7), isEmpty);
      expect(service.draft(runId: 7, draftId: draft.id), isNull);
      expect(
        service.navigationTrail(runId: 7, sessionId: opened.sessionId),
        isNull,
      );
    });
  });

  group('browser audit summaries', () {
    test(
      'allow safe browser counts without raw text, values, or query URLs',
      () {
        final summary = AgentCapabilityAudit.outputSummary(
          capabilityName: 'agent_browser_inspect_page',
          category: AgentPermissionCategory.browserInspect,
          permissionDecision: AgentPermissionDecision.allow,
          status: AgentRunStepStatus.completed,
          result: {
            'host': 'example.com',
            'url': 'https://example.com/path?token=secret',
            'navigation_status': 'completed',
            'page_count': 2,
            'same_domain_hop_count': 1,
            'max_pages': 4,
            'max_same_domain_hops': 3,
            'current_host': 'example.com',
            'target_host': 'example.com',
            'cross_domain': false,
            'snapshot_text_char_count': 1234,
            'element_count': 4,
            'field_count': 2,
            'sensitive_field_count': 1,
            'text': 'private page body',
            'form_values': {'email': 'private@example.com'},
            'cookies': 'session=private',
          },
        );

        final encoded = jsonEncode(summary);

        expect(encoded, contains('snapshot_text_char_count'));
        expect(encoded, contains('page_count'));
        expect(encoded, contains('same_domain_hop_count'));
        expect(encoded, contains('current_host'));
        expect(encoded, contains('example.com'));
        expect(encoded, isNot(contains('token=secret')));
        expect(encoded, isNot(contains('private page body')));
        expect(encoded, isNot(contains('private@example.com')));
        expect(encoded, isNot(contains('session=private')));
      },
    );
  });
}

class _FakeBrowserSessionEngine implements BrowserSessionEngine {
  _FakeBrowserSessionEngine(this.now);

  final DateTime Function() now;
  final opened = <Uri>[];
  final closedSessionIds = <String>[];
  final appliedFillValues = <Map<String, String>>[];
  var openDelay = Duration.zero;
  var openCalls = 0;
  var submitCalls = 0;
  String? lastInspectedSessionId;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    openCalls += 1;
    opened.add(url);
    if (openDelay > Duration.zero) {
      await Future<void>.delayed(openDelay);
    }
    final session = BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
      now: now(),
    ).copyWith(screenshotSupported: true);
    return BrowserNavigationResult.completed(
      session: session,
      snapshot: _snapshot(session),
    );
  }

  @override
  Future<BrowserNavigationResult> goBack(BrowserSession session) async {
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserNavigationResult> goForward(BrowserSession session) async {
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserPageSnapshot> inspect(
    BrowserSession session, {
    required int maxTextChars,
  }) async {
    lastInspectedSessionId = session.id;
    return _snapshot(session);
  }

  @override
  Future<BrowserFormInspection> inspectForms(
    BrowserSession session, {
    required int maxFields,
  }) async {
    return BrowserFormInspection(
      sessionId: session.id,
      url: session.currentUrl!,
      capturedAt: now(),
      fields: _formFields().take(maxFields).toList(growable: false),
      truncated: _formFields().length > maxFields,
    );
  }

  @override
  Future<BrowserScreenshot?> screenshot(BrowserSession session) async {
    return BrowserScreenshot(
      mimeType: 'image/png',
      byteCount: 128,
      capturedAt: now(),
    );
  }

  @override
  Future<BrowserNavigationResult> click(
    BrowserSession session, {
    required String elementId,
  }) async {
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserNavigationResult> followLink(
    BrowserSession session, {
    required String elementId,
  }) async {
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserNavigationResult> applyFillDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async {
    appliedFillValues.add(Map<String, String>.from(draft.fieldValues));
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<BrowserNavigationResult> executeSubmitDraft(
    BrowserSession session,
    BrowserActionDraft draft,
  ) async {
    submitCalls += 1;
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closedSessionIds.add(sessionId);
  }

  BrowserPageSnapshot _snapshot(BrowserSession session) {
    return BrowserPageSnapshot(
      sessionId: session.id,
      url: session.currentUrl!,
      capturedAt: now(),
      title: 'Private page title',
      text: 'private page body with account details',
      elements: [
        BrowserElementSummary(
          id: 'account-link',
          kind: BrowserElementKind.link,
          label: 'Private account',
          href: Uri.parse('https://example.com/account?token=secret'),
        ),
        const BrowserElementSummary(
          id: 'email',
          kind: BrowserElementKind.input,
          label: 'Email address',
          required: true,
          sensitive: true,
        ),
      ],
    );
  }

  List<BrowserFormFieldSummary> _formFields() {
    return const [
      BrowserFormFieldSummary(
        id: 'query',
        kind: BrowserElementKind.input,
        label: 'Search query',
        required: true,
        currentValue: 'Existing Query',
      ),
      BrowserFormFieldSummary(
        id: 'email',
        kind: BrowserElementKind.input,
        inputType: 'email',
        label: 'Email address',
        required: true,
        sensitive: true,
        sensitivity: BrowserFormFieldSensitivity.personal,
        currentValue: 'private@example.com',
      ),
      BrowserFormFieldSummary(
        id: 'password',
        kind: BrowserElementKind.input,
        inputType: 'password',
        label: 'Password',
        sensitive: true,
        sensitivity: BrowserFormFieldSensitivity.credential,
        currentValue: 'secret-password',
      ),
    ];
  }
}

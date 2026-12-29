// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_recovery.dart';

void main() {
  test(
    'local attachment and invalid HTTP arguments never ask for browser recovery',
    () {
      for (final capability in [
        'v2_pdf_read',
        'agent_workspace_extract_ocr',
        'v2_web_extract_url',
      ]) {
        for (final code in [
          'invalid_url',
          'absolute_url_required',
          'missing_url',
        ]) {
          expect(
            AgentBrowserRecovery.fromCapabilityResult(
              capabilityName: capability,
              data: {'error_type': code, 'url': '[invalid url]'},
            ),
            isNull,
            reason: '$capability / $code',
          );
        }
      }
    },
  );

  test('real browser missing input still offers recovery', () {
    expect(
      AgentBrowserRecovery.fromCapabilityResult(
        capabilityName: 'agent_browser_open_page',
        data: {'error_type': 'browser_field_not_found'},
      )?.action,
      AgentBrowserRecoveryAction.attachMissingInfo,
    );
  });

  test(
    'HTTP page recovery is kept while local browser URLs need tool correction',
    () {
      expect(
        AgentBrowserRecovery.fromCapabilityResult(
          capabilityName: 'v2_web_extract_url',
          data: {
            'error_type': 'login_required',
            'url': 'https://example.com/report',
          },
        )?.action,
        AgentBrowserRecoveryAction.openBrowser,
      );
      for (final code in [
        'unsupported_url_scheme',
        'invalid_url',
        'missing_url',
      ]) {
        expect(
          AgentBrowserRecovery.fromCapabilityResult(
            capabilityName: 'agent_browser_open_page',
            data: {'error_type': code, 'url': 'file:///chat/scan.pdf'},
          ),
          isNull,
        );
      }
    },
  );

  group('AgentBrowserRecoveryTaxonomy', () {
    test(
      'stale engine handles do not ask the user for missing information',
      () {
        for (final code in [
          'invalid_session_id',
          'browser_session_not_found',
        ]) {
          expect(
            AgentBrowserRecoveryTaxonomy.classify(errorType: code),
            isNull,
            reason: code,
          );
        }
      },
    );

    test('maps browser failures to blocked reasons and actions', () {
      expect(
        AgentBrowserRecoveryTaxonomy.classify(errorType: 'login_required'),
        AgentBrowserBlockedReason.loginRequired,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.actionFor(
          AgentBrowserBlockedReason.loginRequired,
        ),
        AgentBrowserRecoveryAction.openBrowser,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.classify(errorType: 'captcha_detected'),
        AgentBrowserBlockedReason.captchaRequired,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.classify(
          errorType: 'unsupported_js_engine',
        ),
        AgentBrowserBlockedReason.unsupportedPage,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.actionFor(
          AgentBrowserBlockedReason.unsupportedPage,
          hasHttpFallback: true,
        ),
        AgentBrowserRecoveryAction.tryHttpFetchFallback,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.classify(
          errorType: 'browser_link_not_found',
        ),
        AgentBrowserBlockedReason.ambiguousTarget,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.actionFor(
          AgentBrowserBlockedReason.ambiguousTarget,
        ),
        AgentBrowserRecoveryAction.chooseTarget,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.classify(errorType: 'missing_url'),
        AgentBrowserBlockedReason.missingUserInput,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.classify(
          errorType: 'prohibited_browser_field_value',
        ),
        AgentBrowserBlockedReason.manualInputRequired,
      );
      expect(
        AgentBrowserRecoveryTaxonomy.classify(navigationStatus: 'timed_out'),
        AgentBrowserBlockedReason.navigationTimeout,
      );
    });
  });

  group('AgentBrowserRecovery metadata', () {
    test('persists only sanitized recovery fields', () {
      final recovery = AgentBrowserRecovery.pending(
        reason: AgentBrowserBlockedReason.loginRequired,
        action: AgentBrowserRecoveryAction.openBrowser,
        capabilityName: 'agent_browser_open_page',
        sessionId: 'browser-session-1',
        host: 'Example.COM',
        path: '/login?token=secret',
        targetId: 'raw label target',
        fallbackUrl: Uri.parse('https://example.com/public?token=secret'),
        createdAt: DateTime.utc(2026, 7, 1, 10),
      );

      final encoded = jsonEncode(recovery.toJson());

      expect(encoded, contains('example.com'));
      expect(encoded, contains('browser-session-1'));
      expect(encoded, isNot(contains('token=secret')));
      expect(encoded, isNot(contains('raw label target')));
      expect(encoded, isNot(contains('fallback_url')));
    });

    test('capability result keeps only queryless HTTP fallback URL', () {
      final recovery = AgentBrowserRecovery.pending(
        reason: AgentBrowserBlockedReason.navigationTimeout,
        action: AgentBrowserRecoveryAction.tryHttpFetchFallback,
        fallbackUrl: Uri.parse('https://example.com/public/report'),
        createdAt: DateTime.utc(2026, 7, 1, 10),
      );

      final data = recovery.toCapabilityResultJson();

      expect(data['fallback_available'], isTrue);
      expect(data['fallback_url'], 'https://example.com/public/report');
      expect(jsonEncode(data), isNot(contains('?')));
      expect(jsonEncode(data), isNot(contains('#')));
    });
  });
}

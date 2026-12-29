// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/data/providers/agent_chat_settings_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_host_resolution.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';

void main() {
  test('agent lifecycle markers have distinct control-flow codes', () {
    const cancelled = AgentRunCancelledException();
    const feedbackPause = AgentRunFeedbackPauseException();

    _expectFieldless(cancelled, AppErrorCode.agentRunCancelled);
    _expectFieldless(feedbackPause, AppErrorCode.agentRunFeedbackPaused);
    expect(cancelled.errorCode, isNot(feedbackPause.errorCode));
  });

  test('BrowserSessionException maps known and future bridge reasons', () {
    const mappings = <String, String>{
      'timeout': AppErrorCode.agentBrowserTimedOut,
      'cancelled': AppErrorCode.agentBrowserCancelled,
      'browser_session_not_found': AppErrorCode.agentBrowserSessionNotFound,
      'browser_action_draft_not_found':
          AppErrorCode.agentBrowserActionDraftNotFound,
      'browser_engine_unavailable': AppErrorCode.agentBrowserEngineUnavailable,
      'invalid_field_values': AppErrorCode.agentBrowserInvalidFieldValues,
      'browser_session_busy': AppErrorCode.agentBrowserSessionBusy,
      'browser_page_bridge_unavailable':
          AppErrorCode.agentBrowserPageBridgeUnavailable,
      'element_not_found': AppErrorCode.agentBrowserElementNotFound,
      'activation_failed': AppErrorCode.agentBrowserActivationFailed,
    };

    expect({
      mappings['element_not_found'],
      mappings['activation_failed'],
    }, hasLength(2));
    for (final entry in mappings.entries) {
      final status = switch (entry.key) {
        'timeout' => BrowserNavigationStatus.timedOut,
        'cancelled' => BrowserNavigationStatus.cancelled,
        _ => BrowserNavigationStatus.failed,
      };
      final error = BrowserSessionException(
        status: status,
        errorType: entry.key,
      );

      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value, reason: entry.key);
      expect(error.fields.keys, {'status'});
      expect(error.fields['status']!.encoded, status.jsonName);
    }

    const future = BrowserSessionException(
      status: BrowserNavigationStatus.failed,
      errorType: 'some_future_reason_from_the_bridge',
    );
    expect(future.errorCode, AppErrorCode.agentBrowserFailureUnclassified);
    expect(future.fields['status']!.encoded, 'failed');
    expect(
      const BrowserSessionException.timedOut().errorCode,
      AppErrorCode.agentBrowserTimedOut,
    );
    expect(
      const BrowserSessionException.cancelled().errorCode,
      AppErrorCode.agentBrowserCancelled,
    );
  });

  test('BrowserHostResolutionException preserves its string fallback', () {
    const known = BrowserHostResolutionException('blocked_or_unresolved_host');
    const future = BrowserHostResolutionException('future_resolution_reason');

    _expectFieldless(known, AppErrorCode.agentBrowserHostBlockedOrUnresolved);
    _expectFieldless(
      future,
      AppErrorCode.agentBrowserHostResolutionUnclassified,
    );
  });

  test('OCR exceptions carry bounded causes and stay content-free', () {
    const ocr = AgentOcrException(
      'private model output',
      reason: AgentOcrFailureReason.parseFailed,
    );
    const annotation = AgentUiAnnotationException(
      'private screenshot detail',
      reason: AgentOcrFailureReason.parseFailed,
    );

    _expectFieldless(ocr, 'parse_failed');
    _expectFieldless(annotation, 'parse_failed');
    expect(
      [
        ...ocr.fields.values,
        ...annotation.fields.values,
      ].map((value) => value.encoded),
      isNot(contains('private model output')),
    );
    expect(
      [
        ...ocr.fields.values,
        ...annotation.fields.values,
      ].map((value) => value.encoded),
      isNot(contains('private screenshot detail')),
    );
  });

  test('workspace file operation enum maps exhaustively and distinctly', () {
    const mappings = <AgentWorkspaceFileOperationError, String>{
      AgentWorkspaceFileOperationError.fileNotFound:
          AppErrorCode.agentWorkspaceFileNotFound,
      AgentWorkspaceFileOperationError.invalidFileName:
          AppErrorCode.agentWorkspaceInvalidFileName,
      AgentWorkspaceFileOperationError.targetConflict:
          AppErrorCode.agentWorkspaceTargetConflict,
      AgentWorkspaceFileOperationError.pathIsolationFailed:
          AppErrorCode.agentWorkspacePathIsolationFailed,
    };

    expect(mappings.keys.toSet(), AgentWorkspaceFileOperationError.values);
    expect(mappings.values.toSet(), hasLength(mappings.length));
    for (final entry in mappings.entries) {
      final error = AgentWorkspaceFileOperationException(entry.key);
      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value, reason: entry.key.name);
      expect(error.fields, isEmpty);
    }
  });

  test('capability cancellation and unresolved settings are classified', () {
    const capabilityCancelled = AgentCapabilityCancelledException();
    const settingsUnavailable = AgentChatSettingsUnavailableException();

    _expectFieldless(
      capabilityCancelled,
      AppErrorCode.agentCapabilityCancelled,
    );
    _expectFieldless(
      settingsUnavailable,
      AppErrorCode.agentChatSettingsUnavailable,
    );
  });
}

void _expectFieldless(LoggableError error, String expectedCode) {
  expect(error, isA<Exception>());
  expect(error.errorCode, expectedCode);
  expect(error.fields, isEmpty);
}

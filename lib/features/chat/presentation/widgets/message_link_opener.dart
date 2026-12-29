// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:markdown/markdown.dart' as md;

import 'package:url_launcher/url_launcher.dart';

import '../../../../core/config/interaction_budgets.dart';

import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../workspace/domain/workspace_path.dart';
import '../../../workspace/presentation/providers/workspace_browser_providers.dart';
import '../../../workspace/presentation/screens/workspace_file_viewer_screen.dart';
import '../providers/chat_providers.dart';

/// Opens a transcript link using its original conversation's workspace.
/// Project ownership is resolved only when a destination requires that mount.
void openConversationMessageLink(
  String url, {
  required BuildContext context,
  required WidgetRef ref,
  required int conversationId,
}) => _openConversationLinkHandled(
  url,
  context: context,
  ref: ref,
  workspace: WorkspaceLocation.chat(
    conversationId,
    const WorkspacePath.root(WorkspaceMount.chat),
  ),
);

void _openConversationLinkHandled(
  String url, {
  required BuildContext context,
  required WidgetRef ref,
  required WorkspaceLocation workspace,
}) {
  unawaited(() async {
    try {
      var owner = workspace;
      final path = resolveWorkspaceMessageLink(url, base: workspace.path);
      if (path?.mount == WorkspaceMount.project && owner.projectId == null) {
        final conversation = await ref
            .read(conversationProvider(owner.conversationId!).future)
            .timeout(InteractionBudgets.storage);
        if (!context.mounted) return;
        if (conversation?.projectId == null) {
          AppLogger.instance.event(
            LogEvents.chatMessageLinkOpenDegraded,
            fields: {'reason': LogValue.token('project_scope_unavailable')},
          );
          return;
        }
        owner = WorkspaceLocation.chat(
          workspace.conversationId,
          workspace.path,
          projectId: conversation!.projectId,
        );
      }
      if (!context.mounted) return;
      await _openMessageLink(
        url,
        context: context,
        workspace: owner,
        onWorkspaceLink: (linkContext, link, file) =>
            _openConversationLinkHandled(
              link,
              context: linkContext,
              ref: ref,
              workspace: file,
            ),
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.chatMessageLinkOpenDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
      );
    }
  }());
}

/// Opens a link tapped inside rendered message Markdown.
///
/// Opens workspace files in their owning chat and permitted external links
/// through the platform. Previews reuse the same handler for their citations.
void openMessageLink(
  String url, {
  BuildContext? context,
  WorkspaceLocation? workspace,
}) {
  unawaited(
    _openMessageLink(url, context: context, workspace: workspace).catchError((
      Object error,
    ) {
      AppLogger.instance.event(
        LogEvents.chatMessageLinkOpenDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
      );
    }),
  );
}

/// Schemes a tapped message link may hand to another app. Message Markdown
/// comes from model output and from Hermes agents, so other schemes
/// (intent:, file:, custom app schemes) are refused rather than launched.
const _launchableSchemes = {'http', 'https', 'mailto'};

// Some rendered Markdown callbacks retain CommonMark's angle destination
// wrapper or optional title. Parse those shapes with the shipped Markdown
// parser; an already extracted href (including spaces) stays unchanged.
String? _normalizeMarkdownLinkDestination(String raw) {
  if (!raw.startsWith('<') && !RegExp(r'''\s+["']''').hasMatch(raw)) {
    return raw;
  }
  final nodes = md.Document().parseInline('[link]($raw)');
  if (nodes.length != 1 || nodes.single is! md.Element) return null;
  final link = nodes.single as md.Element;
  return link.tag == 'a' ? link.attributes['href'] : null;
}

/// Resolves a relative Markdown file link without escaping its workspace mount.
/// Explicit mount paths remain confined by [WorkspacePath] and the host's scope.
WorkspacePath? resolveWorkspaceMessageLink(String url, {WorkspacePath? base}) {
  try {
    final destination = _normalizeMarkdownLinkDestination(url);
    if (destination == null) return null;
    final uri = Uri.parse(destination);
    if (uri.hasScheme || uri.hasAuthority || uri.hasQuery || uri.path.isEmpty) {
      return null;
    }
    final decoded = Uri.decodeComponent(uri.path);
    if (decoded.startsWith('//') || decoded.contains('\\')) return null;
    if (decoded.startsWith('/')) return WorkspacePath.tryParse(decoded);
    final directory =
        base?.parent ?? WorkspacePath.root(base?.mount ?? WorkspaceMount.chat);
    final parts = directory.relative.isEmpty
        ? <String>[]
        : directory.relative.split('/');
    for (final part in decoded.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (parts.isEmpty) return null;
        parts.removeLast();
      } else {
        parts.add(part);
      }
    }
    return WorkspacePath.tryParse(
      '/${directory.mount.name}/${parts.join('/')}',
    );
  } on FormatException {
    AppLogger.instance.event(
      LogEvents.chatMessageLinkOpenDegraded,
      fields: {'reason': LogValue.token('invalid_workspace_link')},
    );
    return null;
  }
}

Future<void> _openMessageLink(
  String url, {
  BuildContext? context,
  WorkspaceLocation? workspace,
  void Function(BuildContext context, String url, WorkspaceLocation file)?
  onWorkspaceLink,
}) async {
  if (url.isEmpty) return;
  final destination = _normalizeMarkdownLinkDestination(url);
  if (destination == null) {
    AppLogger.instance.event(
      LogEvents.chatMessageLinkOpenDegraded,
      fields: {'reason': LogValue.token('invalid_markdown_destination')},
    );
    return;
  }
  if (context != null && context.mounted && workspace != null) {
    final path = resolveWorkspaceMessageLink(destination, base: workspace.path);
    if (path != null &&
        (path.mount != WorkspaceMount.chat ||
            workspace.conversationId != null) &&
        (path.mount != WorkspaceMount.project || workspace.projectId != null)) {
      final file = workspace.at(path);
      await openWorkspaceFile(
        context,
        file,
        onLinkTap: (linkContext, link) {
          if (onWorkspaceLink != null) {
            onWorkspaceLink(linkContext, link, file);
          } else {
            openMessageLink(link, context: linkContext, workspace: file);
          }
        },
      );
      return;
    }
  }
  await launchExternalMessageLink(
    destination,
    context: context,
    failureEvent: LogEvents.chatMessageLinkOpenDegraded,
  );
}

/// Hands a permitted external link to the platform. Inline Markdown links,
/// citation badges and the Links section's chips and cards all open here.
///
/// There is no `canLaunchUrl` gate: Android 11+ package visibility can make
/// it answer false while a browser is installed, which silently swallowed
/// taps. A link that does not open says so instead.
Future<void> launchExternalMessageLink(
  String url, {
  BuildContext? context,
  required LogEvent failureEvent,
}) async {
  final uri = Uri.tryParse(url);
  if (uri == null) {
    AppLogger.instance.event(
      failureEvent,
      fields: {'reason': LogValue.token('invalid_url')},
    );
  } else if (!_launchableSchemes.contains(uri.scheme.toLowerCase())) {
    AppLogger.instance.event(
      LogEvents.chatMessageLinkOpenDegraded,
      fields: {'reason': LogValue.token('scheme_not_allowed')},
    );
  } else {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
      AppLogger.instance.event(
        failureEvent,
        fields: {'reason': LogValue.token('launch_refused')},
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        failureEvent,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
  if (context == null || !context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  AppFeedback.error(context, l10n.couldNotOpenUrl(l10n.unknownError));
}

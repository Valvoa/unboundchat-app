// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../subscription/presentation/widgets/subscription_widgets.dart'
    show FeatureTint;
import '../../../connectors/data/mcp_server_repository.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/dialog_primitives.dart';

/// Saved remote MCP servers for the current local account.
class McpServersSettingsScreen extends ConsumerStatefulWidget {
  const McpServersSettingsScreen({super.key});

  @override
  ConsumerState<McpServersSettingsScreen> createState() =>
      _McpServersSettingsScreenState();
}

class _McpServersSettingsScreenState
    extends ConsumerState<McpServersSettingsScreen> {
  Future<List<McpServer>>? _servers;

  void _reload() {
    setState(() {
      _servers = ref.read(mcpServerRepositoryProvider).listServers();
    });
  }

  @override
  void initState() {
    super.initState();
    _servers = ref.read(mcpServerRepositoryProvider).listServers();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final repository = ref.watch(mcpServerRepositoryProvider);
    return SettingsScaffold(
      title: l10n.mcpServers,
      child: FutureBuilder<List<McpServer>>(
        future: _servers,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('mcp_servers_load'),
                'errorRuntimeType': LogValue.errorType(snapshot.error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: snapshot.error,
            );
            return Center(child: Text(l10n.couldNotLoadThisSection));
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          return ListView(
            children: [
              SectionHeader(label: l10n.mcpServers),
              SettingsCard(
                children: [
                  for (final server in snapshot.data!)
                    Interactive(
                      style: InteractiveStyle.settingsRow,
                      onTap: () => _showServerActions(server),
                      semanticLabel:
                          '${server.name}, ${server.url.host}, ${l10n.mcpToolCount(server.toolCountCached)}',
                      child: Row(
                        children: [
                          const SettingsIconTile(
                            icon: AppIcons.plug,
                            tint: FeatureTint.neutral,
                            hovered: false,
                          ),
                          const SizedBox(width: AppSpacing.m),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  server.name,
                                  style: AppTypography.settingsTitle.copyWith(
                                    color: context.chroma.textPrimary,
                                  ),
                                ),
                                Text(
                                  server.url.toString(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.mono.copyWith(
                                    color: context.chroma.textTertiary,
                                  ),
                                ),
                                if (server.lastError != null)
                                  Text(
                                    _errorLabel(l10n, server.lastError!),
                                    style: AppTypography.supporting.copyWith(
                                      color: context.chroma.danger,
                                    ),
                                  ),
                                const SizedBox(height: AppSpacing.xs),
                                CapabilityTag(
                                  label: server.enabled
                                      ? l10n.mcpToolCount(
                                          server.toolCountCached,
                                        )
                                      : l10n.off,
                                  variant: server.enabled
                                      ? CapabilityTagVariant.ok
                                      : CapabilityTagVariant.neutral,
                                ),
                              ],
                            ),
                          ),
                          Semantics(
                            label:
                                '${server.name}: '
                                '${server.enabled ? l10n.enabled : l10n.disabled}',
                            child: Switch(
                              value: server.enabled,
                              onChanged: (value) async {
                                try {
                                  await repository.setEnabled(server.id, value);
                                  if (mounted) _reload();
                                } on Object {
                                  if (context.mounted) {
                                    AppFeedback.error(
                                      context,
                                      l10n.mcpSaveError,
                                    );
                                  }
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.l),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: FilledButton.icon(
                  onPressed:
                      snapshot.data!.length < McpServerRepository.maxServers
                      ? _showAddDialog
                      : null,
                  icon: const Icon(AppIcons.add),
                  label: Text(l10n.mcpAddServer),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _showServerActions(McpServer server) async {
    final l10n = AppLocalizations.of(context)!;
    final repository = ref.read(mcpServerRepositoryProvider);
    final action = await showAppDialog<String>(
      context: context,
      builder: (context) => AppDialog(
        title: server.name,
        body: Text(server.url.host),
        actions: [
          AppDialogButton(
            label: l10n.delete,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, 'delete'),
          ),
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
          ),
        ],
      ),
    );
    if (action == 'delete') {
      try {
        await repository.deleteServer(server.id);
      } on Object {
        if (mounted) AppFeedback.error(context, l10n.mcpSaveError);
      }
    }
    if (mounted) _reload();
  }

  Future<void> _showAddDialog() async {
    final l10n = AppLocalizations.of(context)!;
    final repository = ref.read(mcpServerRepositoryProvider);
    final name = TextEditingController();
    final url = TextEditingController();
    final token = TextEditingController();
    String? feedback;
    McpConnectionTestResult? testedConnection;
    int connectionGeneration = 0;
    int? testedGeneration;
    bool working = false;
    ModalRoute<void>? formRoute;
    await showAppSheet<void>(
      context: context,
      isDismissible: false,
      isScrollControlled: true,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, update) {
          formRoute ??= ModalRoute.of<void>(dialogContext);
          final parsed = Uri.tryParse(url.text.trim());
          final valid =
              name.text.trim().isNotEmpty &&
              name.text.trim().length <= 60 &&
              parsed != null &&
              McpServerRepository.isAllowedUrl(parsed);
          return AppDialog(
            title: l10n.mcpAddServer,
            body: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: name,
                    maxLength: 60,
                    decoration: InputDecoration(labelText: l10n.name),
                    onChanged: (_) => update(() {}),
                  ),
                  TextField(
                    controller: url,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(labelText: l10n.mcpServerUrl),
                    onChanged: (_) => update(() {
                      connectionGeneration++;
                      testedConnection = null;
                      testedGeneration = null;
                      feedback = null;
                    }),
                  ),
                  TextField(
                    controller: token,
                    obscureText: true,
                    decoration: InputDecoration(
                      labelText: l10n.mcpBearerTokenOptional,
                    ),
                    onChanged: (_) => update(() {
                      connectionGeneration++;
                      testedConnection = null;
                      testedGeneration = null;
                      feedback = null;
                    }),
                  ),
                  if (parsed?.scheme == 'http')
                    Text(l10n.mcpPrivateHttpWarning),
                  if (feedback != null) Text(feedback!),
                  if (working) const CircularProgressIndicator(),
                ],
              ),
            ),
            actions: [
              AppDialogButton(
                label: l10n.cancel,
                variant: AppDialogButtonVariant.ghost,
                onPressed: working ? null : () => Navigator.pop(dialogContext),
              ),
              AppDialogButton(
                label: l10n.testConnection,
                onPressed: !valid || working
                    ? null
                    : () async {
                        final generation = connectionGeneration;
                        final stopwatch = Stopwatch()..start();
                        final bearerToken = token.text.trim();
                        AppLogger.instance.event(
                          LogEvents.performanceLifecycleCallbackObserved,
                          fields: {
                            'entityKind': LogValue.token('mcp_connection_test'),
                            'generation': LogValue.count(generation),
                            'state': LogValue.token('started'),
                          },
                        );
                        update(() {
                          working = true;
                          testedConnection = null;
                          testedGeneration = null;
                          feedback = null;
                        });
                        bool acceptsCompletion() {
                          // Edits retire the probe even if the user types the
                          // original endpoint or credential again later.
                          final current =
                              dialogContext.mounted &&
                              generation == connectionGeneration;
                          if (!current) {
                            AppLogger.instance.event(
                              LogEvents.uiActionAbandoned,
                              fields: {
                                'entityKind': LogValue.token(
                                  'mcp_connection_test',
                                ),
                                'generation': LogValue.count(generation),
                                'state': LogValue.token('stale'),
                                'elapsedMs': LogValue.elapsed(
                                  stopwatch.elapsed,
                                ),
                              },
                            );
                          }
                          return current;
                        }

                        try {
                          final result = await repository.testConnection(
                            parsed,
                            bearerToken: bearerToken.isEmpty
                                ? null
                                : bearerToken,
                          );
                          if (!acceptsCompletion()) return;
                          if (result.errorCode == null) {
                            AppLogger.instance.event(
                              LogEvents.apiConnectionTestOk,
                              fields: {
                                'entityKind': LogValue.token(
                                  'mcp_connection_test',
                                ),
                                'generation': LogValue.count(generation),
                                'count': LogValue.count(result.tools.length),
                                'elapsedMs': LogValue.elapsed(
                                  stopwatch.elapsed,
                                ),
                              },
                            );
                          }
                          update(() {
                            testedGeneration = generation;
                            testedConnection = result.errorCode == null
                                ? result
                                : null;
                            feedback = result.errorCode == null
                                ? l10n.mcpToolCount(result.tools.length)
                                : _errorLabel(l10n, result.errorCode!);
                          });
                        } catch (error, stackTrace) {
                          AppLogger.instance.event(
                            error is TimeoutException
                                ? LogEvents.uiActionTimedOut
                                : LogEvents.uiActionFailed,
                            fields: {
                              'entityKind': LogValue.token(
                                'mcp_connection_test',
                              ),
                              'generation': LogValue.count(generation),
                              ...failureReasonFields(
                                error,
                                fallbackCode: AppErrorCode.mcpProtocolError,
                              ),
                              'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
                            },
                            error: error,
                            stackTrace: stackTrace,
                          );
                          if (!acceptsCompletion()) return;
                          update(() => feedback = l10n.mcpUnreachable);
                        } finally {
                          if (dialogContext.mounted) {
                            update(() => working = false);
                          }
                        }
                      },
              ),
              AppDialogButton(
                label: l10n.save,
                onPressed: !valid || working
                    ? null
                    : () async {
                        final initialTools =
                            testedGeneration == connectionGeneration
                            ? testedConnection?.tools
                            : null;
                        final stopwatch = Stopwatch()..start();
                        final operationId = identityHashCode(stopwatch);
                        AppLogger.instance.event(
                          LogEvents.performanceLifecycleCallbackObserved,
                          fields: {
                            'entityKind': LogValue.token('mcp_server_save'),
                            'operationId': LogValue.count(operationId),
                            'state': LogValue.token('started'),
                            'tested': LogValue.flag(initialTools != null),
                            'count': LogValue.count(initialTools?.length ?? 0),
                          },
                        );
                        update(() => working = true);
                        try {
                          await repository.addServer(
                            name: name.text,
                            url: parsed,
                            bearerToken: token.text.trim().isEmpty
                                ? null
                                : token.text.trim(),
                            initialTools: initialTools,
                          );
                          AppLogger.instance.event(
                            LogEvents.performanceLifecycleCallbackObserved,
                            fields: {
                              'entityKind': LogValue.token('mcp_server_save'),
                              'operationId': LogValue.count(operationId),
                              'state': LogValue.token('ok'),
                              'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
                            },
                          );
                          if (dialogContext.mounted) {
                            Navigator.pop(dialogContext);
                          }
                          if (mounted) _reload();
                        } catch (error, stackTrace) {
                          AppLogger.instance.event(
                            error is TimeoutException
                                ? LogEvents.uiActionTimedOut
                                : LogEvents.uiActionFailed,
                            fields: {
                              'entityKind': LogValue.token('mcp_server_save'),
                              'operationId': LogValue.count(operationId),
                              ...failureReasonFields(
                                error,
                                fallbackCode:
                                    AppErrorCode.operationInvalidState,
                              ),
                              'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
                            },
                            error: error,
                            stackTrace: stackTrace,
                          );
                          if (dialogContext.mounted) {
                            update(() {
                              working = false;
                              feedback = l10n.mcpSaveError;
                            });
                          }
                        }
                      },
              ),
            ],
          );
        },
      ),
    );
    // The pop future resolves before the closing transition removes fields.
    await formRoute?.completed;
    name.dispose();
    url.dispose();
    token.dispose();
  }
}

String _errorLabel(AppLocalizations l10n, String code) => switch (code) {
  AppErrorCode.mcpAuthFailed => l10n.mcpAuthError,
  AppErrorCode.mcpProtocolError => l10n.mcpProtocolError,
  _ => l10n.mcpUnreachable,
};

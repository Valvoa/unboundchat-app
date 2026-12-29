// SPDX-License-Identifier: MIT
import '../../agent/data/providers/agent_engagement_provider.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../core/utils/native_dialog_scope.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/app_chroma.dart';
import '../../../core/config/typography.dart';
import '../../../shared/utils/app_overlays.dart';
import '../../../shared/widgets/app_feedback.dart';
import '../../../shared/widgets/open_rail/kit/key_field.dart';
import '../../settings/presentation/widgets/dialog_primitives.dart';
import '../../settings/presentation/widgets/settings_card.dart';
import '../../settings/presentation/widgets/settings_row.dart';
import '../../settings/presentation/widgets/settings_scaffold.dart';
import '../data/ssh_authority_service.dart';
import '../data/ssh_control_service.dart';
import '../domain/ssh_target_definition.dart';

class SshTargetsScreen extends ConsumerStatefulWidget {
  const SshTargetsScreen({super.key, this.loadTargets});

  final Future<List<SshTargetDefinition>> Function()? loadTargets;

  @override
  ConsumerState<SshTargetsScreen> createState() => _SshTargetsScreenState();
}

class _SshTargetsScreenState extends ConsumerState<SshTargetsScreen> {
  @override
  void initState() {
    super.initState();
    ref.read(agentEngagementProvider)('ssh_targets_opened');
  }

  late Future<SshTargetList> _targets = _load();

  Future<SshTargetList> _load() => loadSshTargetList(() async {
    final load = widget.loadTargets;
    if (load != null) return SshTargetList(await load());
    return ref.read(sshAuthorityServiceProvider).listTargetsForDisplay();
  });

  void _refresh() {
    if (!mounted) return;
    final targets = _load();
    setState(() {
      _targets = targets;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.sshTargets,
      actions: [
        IconButton(
          tooltip: l10n.sshAddTarget,
          icon: const Icon(AppIcons.add),
          onPressed: () async {
            await showAppDialog<void>(
              context: context,
              builder: (_) => const _SshTargetDialog(),
            );
            if (mounted) _refresh();
          },
        ),
      ],
      child: FutureBuilder<SshTargetList>(
        future: _targets,
        builder: (context, snapshot) {
          if (!snapshot.hasData && !snapshot.hasError) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError ||
              snapshot.data?.state == SshTargetListState.failed) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('ssh_targets_load'),
                'errorRuntimeType': LogValue.errorType(snapshot.error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: snapshot.error,
            );
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(l10n.sshUnavailable),
                  const SizedBox(height: AppSpacing.m),
                  AppDialogButton(label: l10n.retry, onPressed: _refresh),
                ],
              ),
            );
          }
          final result = snapshot.data!;
          final targets = result.targets;
          final stateLabel = switch (result.state) {
            SshTargetListState.signedOut => l10n.signedOut,
            SshTargetListState.syncNotReady => l10n.syncNotConfigured,
            SshTargetListState.offline => l10n.syncOffline,
            _ => null,
          };
          return ListView(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
            children: [
              if (stateLabel != null)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    AppSpacing.l,
                    0,
                    AppSpacing.l,
                    AppSpacing.l,
                  ),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      stateLabel,
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textSecondary,
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: AppSpacing.l,
                ),
                child: Text(
                  l10n.sshGrantWarning,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              if (targets.isEmpty)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.xl),
                    child: Text(
                      l10n.sshTargetsSubtitle,
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textSecondary,
                      ),
                    ),
                  ),
                )
              else
                SettingsCard(
                  children: [
                    for (final target in targets)
                      SettingsRow(
                        icon: AppIcons.terminal,
                        title: target.label,
                        subtitle:
                            '${target.username}@${target.host}:${target.port} · ${target.hostKeyType}',
                        showChevron: false,
                        onTap: () async {
                          await showAppDialog<void>(
                            context: context,
                            builder: (_) => _SshTargetDialog(existing: target),
                          );
                          if (mounted) _refresh();
                        },
                        trailing: IconButton(
                          tooltip: l10n.delete,
                          icon: const Icon(AppIcons.deleteOutline),
                          onPressed: () async {
                            final confirmed = await showAppDialog<bool>(
                              context: context,
                              builder: (dialogContext) => AppDialog(
                                title: l10n.delete,
                                body: Text(l10n.sshDeleteWarning),
                                actions: [
                                  AppDialogButton(
                                    label: l10n.cancel,
                                    variant: AppDialogButtonVariant.ghost,
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, false),
                                  ),
                                  AppDialogButton(
                                    label: l10n.delete,
                                    variant: AppDialogButtonVariant.destructive,
                                    onPressed: () =>
                                        Navigator.pop(dialogContext, true),
                                  ),
                                ],
                              ),
                            );
                            if (confirmed != true) return;
                            try {
                              await ref
                                  .read(sshAuthorityServiceProvider)
                                  .deleteTarget(target.id);
                              if (mounted) _refresh();
                            } catch (error) {
                              if (context.mounted) {
                                AppFeedback.error(context, l10n.sshUnavailable);
                              }
                            }
                          },
                        ),
                      ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }
}

class _SshTargetDialog extends ConsumerStatefulWidget {
  const _SshTargetDialog({this.existing});
  final SshTargetDefinition? existing;

  @override
  ConsumerState<_SshTargetDialog> createState() => _SshTargetDialogState();
}

class _SshTargetDialogState extends ConsumerState<_SshTargetDialog> {
  late final label = TextEditingController(text: widget.existing?.label);
  late final host = TextEditingController(text: widget.existing?.host);
  late final port = TextEditingController(
    text: '${widget.existing?.port ?? 22}',
  );
  late final username = TextEditingController(text: widget.existing?.username);
  final secret = TextEditingController();
  final passphrase = TextEditingController();
  final keyText = TextEditingController();
  late String authentication = widget.existing?.authentication ?? 'key';
  final privateKeyField = GlobalKey<PrivateKeyFieldState>();
  String? keyError;
  bool busy = false;
  String? error;

  @override
  void dispose() {
    label.dispose();
    host.dispose();
    port.dispose();
    username.dispose();
    secret.dispose();
    passphrase.dispose();
    keyText.dispose();
    super.dispose();
  }

  void _keyActivity(
    String name, {
    bool started = false,
    bool cancelled = false,
    Duration elapsed = Duration.zero,
  }) {
    AppLogger.instance.event(
      started
          ? LogEvents.agentCapabilityExecutionStarted
          : cancelled
          ? LogEvents.agentCapabilityExecutionCancelled
          : LogEvents.agentCapabilityExecutionOk,
      fields: {
        'name': LogValue.token(name),
        'elapsedMs': LogValue.elapsed(elapsed),
      },
    );
  }

  void _keyFailure(Object cause) {
    AppLogger.instance.event(
      cause is TimeoutException
          ? LogEvents.uiActionTimedOut
          : LogEvents.uiActionFailed,
      fields: {
        'action': LogValue.token('ssh_private_key'),
        'errorRuntimeType': LogValue.errorType(cause),
        'errorCode': LogValue.errorCode(AppErrorCode.agentSshActionFailed),
      },
    );
    if (mounted) {
      setState(() => keyError = AppLocalizations.of(context)!.sshInvalidKey);
    }
  }

  Future<void> _pasteKey() async {
    if (busy) return;
    final watch = Stopwatch()..start();
    _keyActivity('ssh_key_paste', started: true);
    setState(() => busy = true);
    try {
      final data = await bounded(
        Clipboard.getData(Clipboard.kTextPlain),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.uiActionTimedOut,
        fields: {'action': LogValue.token('ssh_key_paste')},
      );
      if (!mounted || data?.text == null) {
        _keyActivity('ssh_key_paste', cancelled: true, elapsed: watch.elapsed);
        return;
      }
      setState(() {
        keyText.text = data!.text!;
        keyError = null;
      });
      _keyActivity('ssh_key_paste', elapsed: watch.elapsed);
      // log-hygiene: ignore _keyFailure emits the structured event and field error.
    } catch (error) {
      _keyFailure(error);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _importKey() async {
    if (busy) return;
    final watch = Stopwatch()..start();
    _keyActivity('ssh_key_file', started: true);
    setState(() => busy = true);
    try {
      final result = await NativeDialogScope.run(
        () => FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['pem', 'key', 'txt'],
          withReadStream: true,
        ),
      );
      if (!mounted || result == null) {
        _keyActivity('ssh_key_file', cancelled: true, elapsed: watch.elapsed);
        return;
      }
      final file = result.files.single;
      if (file.size > 65536) {
        _keyFailure(const FormatException('invalid_private_key_file'));
        return;
      }
      final bytes =
          file.bytes ??
          (file.readStream == null
              ? null
              : await bounded(
                  _readKeyFile(file.readStream!),
                  within: InteractionBudgets.storage,
                  onTimeout: LogEvents.uiActionTimedOut,
                  fields: {'action': LogValue.token('ssh_key_file')},
                ));
      if (bytes == null || bytes.isEmpty || bytes.length > 65536) {
        _keyFailure(const FormatException('invalid_private_key_file'));
        return;
      }
      final decoded = utf8.decode(bytes);
      setState(() {
        keyText.text = decoded;
        keyError = null;
      });
      _keyActivity('ssh_key_file', elapsed: watch.elapsed);
      // log-hygiene: ignore _keyFailure emits the structured event and field error.
    } catch (error) {
      _keyFailure(error);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<Uint8List> _readKeyFile(Stream<List<int>> stream) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (bytes.length + chunk.length > 65536) {
        throw const FormatException('invalid_private_key_file');
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  Future<void> _save() async {
    final l10n = AppLocalizations.of(context)!;
    final watch = Stopwatch()..start();
    _keyActivity('ssh_target_save', started: true);
    final parsedPort = int.tryParse(port.text);
    privateKeyField.currentState?.conceal();
    final privateKey = normalizeSshPrivateKey(keyText.text);
    if (authentication == 'key' &&
        (privateKey.isNotEmpty || widget.existing?.authentication != 'key') &&
        !isCompleteSshPrivateKey(privateKey)) {
      _keyFailure(const FormatException('invalid_private_key_block'));
      return;
    }
    final credential = authentication == 'key'
        ? privateKey.isEmpty
              ? null
              : jsonEncode({
                  'kind': 'key',
                  'pem': privateKey,
                  'passphrase': passphrase.text.isEmpty
                      ? null
                      : passphrase.text,
                })
        : secret.text.isEmpty
        ? null
        : jsonEncode({'kind': 'password', 'password': secret.text});
    if (parsedPort == null ||
        (credential == null &&
            (widget.existing == null ||
                widget.existing!.authentication != authentication)) ||
        label.text.trim().isEmpty ||
        host.text.trim().isEmpty ||
        username.text.trim().isEmpty) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {
          'action': LogValue.token('ssh_target_save'),
          'errorRuntimeType': LogValue.errorType(
            const FormatException('invalid_target'),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.agentSshActionFailed),
        },
      );
      setState(() => error = l10n.sshInvalidTarget);
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final observed = await ref
          .read(sshControlServiceProvider)
          .probeHostKey(host.text.trim(), parsedPort);
      if (!mounted) return;
      final accepted = await showAppDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.sshConfirmFingerprint),
          content: SelectableText(
            '${observed.type}\n${observed.fingerprint}\n\n${l10n.sshFingerprintWarning}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(l10n.yes),
            ),
          ],
        ),
      );
      if (accepted != true) {
        _keyActivity(
          'ssh_target_save',
          cancelled: true,
          elapsed: watch.elapsed,
        );
        return;
      }
      await ref
          .read(sshAuthorityServiceProvider)
          .saveTarget(
            id: widget.existing?.id,
            label: label.text.trim(),
            host: host.text.trim(),
            port: parsedPort,
            username: username.text.trim(),
            authentication: authentication,
            credential: credential,
            hostKeyType: observed.type,
            hostKeyFingerprint: observed.fingerprint,
            confirmedFingerprint: observed.fingerprint,
          );
      _keyActivity('ssh_target_save', elapsed: watch.elapsed);
      if (mounted) Navigator.pop(context);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {
          'action': LogValue.token('ssh_target_save'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.agentSshActionFailed),
        },
      );
      if (mounted) {
        setState(() => this.error = l10n.sshUnavailable);
        AppFeedback.error(context, l10n.sshUnavailable);
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AppDialog(
      title: widget.existing == null ? l10n.sshAddTarget : l10n.sshEditTarget,
      body: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: label,
                decoration: InputDecoration(labelText: l10n.sshLabel),
              ),
              const SizedBox(height: AppSpacing.m),
              Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: TextField(
                      controller: host,
                      decoration: InputDecoration(labelText: l10n.sshHost),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: TextField(
                      controller: port,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(labelText: l10n.sshPort),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.m),
              TextField(
                controller: username,
                decoration: InputDecoration(labelText: l10n.sshUsername),
              ),
              const SizedBox(height: AppSpacing.m),
              DropdownButtonFormField<String>(
                initialValue: authentication,
                decoration: InputDecoration(labelText: l10n.sshAuthentication),
                items: [
                  DropdownMenuItem(
                    value: 'key',
                    child: Text(l10n.sshPrivateKey),
                  ),
                  DropdownMenuItem(
                    value: 'password',
                    child: Text(l10n.password),
                  ),
                ],
                onChanged: busy
                    ? null
                    : (value) =>
                          setState(() => authentication = value ?? 'key'),
              ),
              if (authentication == 'key') ...[
                PrivateKeyField(
                  key: privateKeyField,
                  controller: keyText,
                  onPaste: _pasteKey,
                  onChooseFile: _importKey,
                  onVisibilityChanged: (shown) => AppLogger.instance.event(
                    LogEvents.agentCapabilityPermissionObserved,
                    fields: {
                      'name': LogValue.token('ssh_key_visibility'),
                      'shown': LogValue.flag(shown),
                    },
                  ),
                  errorText: keyError,
                  enabled: !busy,
                ),
                KeyField(
                  controller: passphrase,
                  label: l10n.sshPassphrase,
                  enabled: !busy,
                ),
              ] else
                KeyField(
                  controller: secret,
                  label: l10n.password,
                  enabled: !busy,
                ),
              if (error != null)
                Text(
                  error!,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.danger,
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: busy ? null : () => Navigator.pop(context),
        ),
        AppDialogButton(label: l10n.save, onPressed: busy ? null : _save),
      ],
    );
  }
}

/// Normalize transport line endings without changing the encoded body.
String normalizeSshPrivateKey(String value) =>
    value.replaceAll('\r\n', '\n').trim();

/// Structural validation only; encrypted keys are authenticated on connection.
bool isCompleteSshPrivateKey(String value) {
  final match = RegExp(
    r'^-----BEGIN ((?:[A-Z0-9]+ )*PRIVATE KEY)-----\n([A-Za-z0-9+/=\n]+)\n-----END \1-----$',
  ).firstMatch(value);
  if (match == null) return false;
  final body = match.group(2)!.replaceAll('\n', '');
  if (body.isEmpty ||
      body.length % 4 != 0 ||
      !RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(body)) {
    return false;
  }
  return true;
}

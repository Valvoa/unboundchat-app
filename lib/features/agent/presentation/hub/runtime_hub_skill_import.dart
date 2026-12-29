// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/utils/native_dialog_scope.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../data/providers/runtime_hub_providers.dart';
import '../../data/runtime/skill_url_fetcher.dart';
import '../../domain/skills/skill_model.dart';
import 'runtime_hub_keys.dart';
import 'runtime_hub_widgets.dart';

enum _ImportSource { file, folder, url }

class _SkillInputTooLarge with LoggableError implements Exception {
  const _SkillInputTooLarge(this.byteCount, this.limit);

  final int byteCount;
  final int limit;

  @override
  String get errorCode => AppErrorCode.workspaceTooLarge;
}

/// Imports a skill from a ZIP or `SKILL.md` file, a folder (desktop) or a web
/// address, after the user reviewed what it contains.
Future<void> showRuntimeHubSkillImport(
  BuildContext context,
  WidgetRef ref,
) async {
  final source = await showAppSheet<_ImportSource>(
    context: context,
    builder: (_) => const _SourceSheet(),
  );
  if (source == null || !context.mounted) return;
  final Future<SkillPackage?> pending = switch (source) {
    _ImportSource.file => _fromFile(context, ref),
    _ImportSource.folder => _fromFolder(context, ref),
    _ImportSource.url => showAppDialog<SkillPackage>(
      context: context,
      builder: (_) => const _UrlDialog(),
    ),
  };
  final package = await pending;
  if (package == null || !context.mounted) return;
  await _review(context, ref, package, source);
}

Future<SkillPackage?> _fromFile(BuildContext context, WidgetRef ref) async {
  final l10n = AppLocalizations.of(context)!;
  final FilePickerResult? picked;
  try {
    picked = await NativeDialogScope.run(
      () => FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['zip', 'md'],
        withData: false,
        withReadStream: true,
      ),
    );
  } on PlatformException catch (error, stackTrace) {
    _logFailure('file', 'picker', error, stackTrace);
    if (context.mounted) {
      AppFeedback.error(context, l10n.runtimeHubImportPickFailed);
    }
    return null;
  }
  if (picked == null || picked.files.isEmpty || !context.mounted) return null;
  final file = picked.files.single;
  final stream = file.readStream;
  if (stream == null) {
    _logFailure('file', 'no_bytes', null, null);
    AppFeedback.error(context, l10n.runtimeHubImportPickFailed);
    return null;
  }
  try {
    // Match the portable package admission ceiling before retaining any
    // payload. Picker metadata is only a hint; count the actual stream too.
    var maxBytes = 20971520;
    if (file.size > maxBytes) {
      throw _SkillInputTooLarge(file.size, maxBytes);
    }
    final payload = BytesBuilder();
    final signature = <int>[];
    await for (final chunk in stream) {
      if (signature.length < 4) {
        signature.addAll(chunk.take(4 - signature.length));
        if (signature.length == 4 &&
            !(signature[0] == 0x50 &&
                signature[1] == 0x4b &&
                signature[2] == 0x03 &&
                signature[3] == 0x04)) {
          maxBytes = 1048576;
        }
      }
      if (chunk.length > maxBytes - payload.length) {
        throw _SkillInputTooLarge(payload.length + chunk.length, maxBytes);
      }
      payload.add(chunk);
    }
    final bytes = payload.takeBytes();
    return await ref.read(runtimeHubSkillTransferProvider).parseBytes(bytes);
  } catch (error, stackTrace) {
    // A bad package fails in the ZIP decoder, the UTF-8 decoder or the
    // SKILL.md parser; each means the same thing to the user.
    _logFailure(
      'file',
      error is _SkillInputTooLarge ? 'too_large' : 'invalid',
      error,
      stackTrace,
    );
    if (context.mounted) {
      AppFeedback.error(context, l10n.runtimeHubImportInvalid);
    }
    return null;
  }
}

Future<SkillPackage?> _fromFolder(BuildContext context, WidgetRef ref) async {
  final l10n = AppLocalizations.of(context)!;
  final String? path;
  try {
    path = await NativeDialogScope.run(
      () =>
          FilePicker.getDirectoryPath(dialogTitle: l10n.runtimeHubImportFolder),
    );
  } on PlatformException catch (error, stackTrace) {
    _logFailure('folder', 'picker', error, stackTrace);
    if (context.mounted) {
      AppFeedback.error(context, l10n.runtimeHubImportPickFailed);
    }
    return null;
  }
  if (path == null || !context.mounted) return null;
  final folder = path;
  return runGuardedAction<SkillPackage>(
    context,
    event: LogEvents.agentRuntimeHubSkillImportFailed,
    fields: {'source': LogValue.token('folder')},
    failureMessage: (l10n) => l10n.runtimeHubImportInvalid,
    action: () => ref.read(runtimeHubSkillTransferProvider).parseFolder(folder),
  );
}

void _logFailure(
  String source,
  String reason,
  Object? error,
  StackTrace? stackTrace,
) {
  AppLogger.instance.event(
    LogEvents.agentRuntimeHubSkillImportFailed,
    fields: {
      'source': LogValue.token(source),
      'reason': LogValue.token(reason),
      'errorRuntimeType': LogValue.errorType(
        error ?? const FormatException('skill_stream_unavailable'),
      ),
      'errorCode': LogValue.errorCode(
        error is LoggableError ? error.errorCode : AppErrorCode.asyncReadFailed,
      ),
      if (error is _SkillInputTooLarge) ...{
        'byteCount': LogValue.count(error.byteCount),
        'limit': LogValue.count(error.limit),
      },
    },
    error: error,
    stackTrace: stackTrace,
  );
}

Future<void> _review(
  BuildContext context,
  WidgetRef ref,
  SkillPackage package,
  _ImportSource source,
) async {
  final l10n = AppLocalizations.of(context)!;
  final repo = await ref.read(runtimeHubSkillRepositoryProvider.future);
  if (!context.mounted) return;
  final exists = (await repo.all(
    includeArchived: true,
  )).any((skill) => skill.name == package.name);
  if (!context.mounted) return;
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialogContext) =>
        _ReviewDialog(package: package, nameTaken: exists),
  );
  if (confirmed != true || !context.mounted) return;
  final done = await runGuardedAction<bool>(
    context,
    event: LogEvents.agentRuntimeHubSkillImportFailed,
    fields: {'source': LogValue.token(source.name)},
    failureMessage: (l10n) => l10n.runtimeHubImportFailed,
    action: () async {
      await repo.importPackage(package, provenance: SkillProvenance.imported);
      return true;
    },
  );
  if (done == true && context.mounted) {
    AppFeedback.success(context, l10n.runtimeHubImported(package.name));
  }
}

class _SourceSheet extends StatelessWidget {
  const _SourceSheet();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.m),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                AppSpacing.m,
                AppSpacing.xl,
                AppSpacing.xs,
              ),
              child: Semantics(
                header: true,
                child: Text(
                  l10n.runtimeHubImportTitle,
                  style: AppTypography.sheetTitle.copyWith(
                    color: c.textPrimary,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xl,
                0,
                AppSpacing.xl,
                AppSpacing.s,
              ),
              child: Text(
                l10n.runtimeHubImportBody,
                style: AppTypography.note.copyWith(
                  fontSize: 13,
                  color: c.textTertiary,
                ),
              ),
            ),
            _SourceRow(
              key: const ValueKey(RuntimeHubKeys.importFile),
              icon: AppIcons.fileArchive,
              title: l10n.runtimeHubImportFile,
              subtitle: l10n.runtimeHubImportFileBody,
              value: _ImportSource.file,
            ),
            if (PlatformUI.isDesktop)
              _SourceRow(
                key: const ValueKey(RuntimeHubKeys.importFolder),
                icon: AppIcons.folderOpenOutlined,
                title: l10n.runtimeHubImportFolder,
                subtitle: l10n.runtimeHubImportFolderBody,
                value: _ImportSource.folder,
              ),
            _SourceRow(
              key: const ValueKey(RuntimeHubKeys.importUrl),
              icon: AppIcons.link,
              title: l10n.runtimeHubImportUrl,
              subtitle: l10n.runtimeHubImportUrlBody,
              value: _ImportSource.url,
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceRow extends StatelessWidget {
  const _SourceRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final _ImportSource value;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Interactive(
      style: InteractiveStyle.row,
      semanticLabel: '$title, $subtitle',
      onTap: () => Navigator.of(context).pop(value),
      child: ExcludeSemantics(
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: c.surfaceRaised,
                borderRadius: BorderRadius.circular(AppRadius.tile),
                border: Border.all(color: c.borderSubtle),
              ),
              alignment: Alignment.center,
              child: Icon(icon, size: 16, color: c.accentInk),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: AppTypography.settingsTitle.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    style: AppTypography.note.copyWith(color: c.textTertiary),
                  ),
                ],
              ),
            ),
            Icon(AppIcons.chevronRight, size: 14, color: c.textDisabled),
          ],
        ),
      ),
    );
  }
}

class _UrlDialog extends ConsumerStatefulWidget {
  const _UrlDialog();

  @override
  ConsumerState<_UrlDialog> createState() => _UrlDialogState();
}

class _UrlDialogState extends ConsumerState<_UrlDialog> {
  final _controller = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String _message(AppLocalizations l10n, SkillUrlFetchFailure failure) =>
      switch (failure) {
        SkillUrlFetchFailure.invalidAddress => l10n.runtimeHubImportUrlInvalid,
        SkillUrlFetchFailure.containsSecret => l10n.runtimeHubImportUrlSecret,
        SkillUrlFetchFailure.redirect => l10n.runtimeHubImportUrlRedirect,
        SkillUrlFetchFailure.httpStatus => l10n.runtimeHubImportUrlStatus,
        SkillUrlFetchFailure.tooLarge => l10n.runtimeHubImportUrlTooLarge,
        SkillUrlFetchFailure.network => l10n.runtimeHubImportUrlNetwork,
      };

  Future<void> _download() async {
    final l10n = AppLocalizations.of(context)!;
    final address = _controller.text;
    try {
      SkillUrlFetcher.parse(address);
    } on SkillUrlFetchException catch (error) {
      setState(() => _error = _message(l10n, error.failure));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final package = await ref
          .read(runtimeHubSkillTransferProvider)
          .fetch(address);
      if (mounted) Navigator.of(context).pop(package);
    } on SkillUrlFetchException catch (error, stackTrace) {
      _logFailure('url', error.failure.name, error, stackTrace);
      if (mounted) setState(() => _error = _message(l10n, error.failure));
    } catch (error, stackTrace) {
      // The download worked but is not a skill package (HTML page, bad ZIP,
      // SKILL.md without a name or description).
      _logFailure('url', 'invalid', error, stackTrace);
      if (mounted) setState(() => _error = l10n.runtimeHubImportUrlNotSkill);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    return AppDialog(
      icon: AppIcons.link,
      title: l10n.runtimeHubImportUrl,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            l10n.runtimeHubImportUrlExplain,
            style: AppTypography.note.copyWith(
              fontSize: 13.5,
              color: c.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          TextField(
            key: const ValueKey(RuntimeHubKeys.importUrlField),
            controller: _controller,
            enabled: !_busy,
            autofocus: true,
            keyboardType: TextInputType.url,
            autocorrect: false,
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => _busy ? null : _download(),
            style: AppTypography.keyMono.copyWith(color: c.textPrimary),
            decoration: appDialogInputDecoration(
              context,
              hint: 'https://…',
            ).copyWith(errorText: _error, errorMaxLines: 3),
          ),
          if (_busy) ...[
            const SizedBox(height: AppSpacing.m),
            Row(
              children: [
                const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: AppSpacing.s),
                Text(
                  l10n.runtimeHubImportDownloading,
                  style: AppTypography.note.copyWith(color: c.textTertiary),
                ),
              ],
            ),
          ],
        ],
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
        ),
        AppDialogButton(
          label: l10n.runtimeHubImportDownload,
          icon: AppIcons.download,
          onPressed: _busy ? null : _download,
        ),
      ],
    );
  }
}

class _ReviewDialog extends StatelessWidget {
  const _ReviewDialog({required this.package, required this.nameTaken});

  final SkillPackage package;
  final bool nameTaken;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final files = package.files.keys.toList()..sort();
    return AppDialog(
      icon: AppIcons.wandSparkles,
      title: l10n.runtimeHubImportReviewTitle,
      maxWidth: 520,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          RuntimeHubCard(
            margin: EdgeInsets.zero,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  package.name,
                  style: AppTypography.rowTitle.copyWith(color: c.textPrimary),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  package.description,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.note.copyWith(
                    fontSize: 13,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                Text(
                  files.isEmpty
                      ? l10n.runtimeHubImportOnlySkillMd
                      : l10n.runtimeHubImportFiles(files.length),
                  style: AppTypography.metaMono.copyWith(color: c.textTertiary),
                ),
                for (final path in files.take(6))
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.metaMono.copyWith(
                        fontSize: 10.5,
                        color: c.textTertiary,
                      ),
                    ),
                  ),
                if (files.length > 6)
                  Text(
                    '…',
                    style: AppTypography.metaMono.copyWith(
                      color: c.textTertiary,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          if (nameTaken)
            AppCallout(
              tone: CalloutTone.error,
              icon: AppIcons.errorOutline,
              message: l10n.runtimeHubImportNameTaken(package.name),
            )
          else
            AppCallout(
              tone: CalloutTone.warning,
              icon: AppIcons.shieldAlert,
              message: l10n.runtimeHubImportTrust,
            ),
        ],
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        AppDialogButton(
          key: const ValueKey(RuntimeHubKeys.importConfirm),
          label: l10n.runtimeHubImportConfirm,
          onPressed: nameTaken ? null : () => Navigator.of(context).pop(true),
        ),
      ],
    );
  }
}

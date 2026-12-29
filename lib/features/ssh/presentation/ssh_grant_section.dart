// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../core/config/spacing.dart';
import '../../../shared/widgets/app_feedback.dart';
import '../data/ssh_authority_service.dart';
import '../domain/ssh_target_definition.dart';

class SshGrantSection extends ConsumerStatefulWidget {
  const SshGrantSection({super.key, required this.conversationId});
  final int conversationId;

  @override
  ConsumerState<SshGrantSection> createState() => _SshGrantSectionState();
}

class _SshGrantSectionState extends ConsumerState<SshGrantSection> {
  late Future<(List<SshTargetDefinition>, Set<String>)> _state = _load();
  bool saving = false;

  Future<(List<SshTargetDefinition>, Set<String>)> _load() async {
    final authority = ref.read(sshAuthorityServiceProvider);
    final targets = await authority.listTargets();
    final grants = await authority.grantedTargets(widget.conversationId);
    return (targets, grants.map((target) => target.id).toSet());
  }

  Future<void> _change(SshTargetDefinition target, bool grant) async {
    final l10n = AppLocalizations.of(context)!;
    if (grant) {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.sshGrantChat),
          content: Text(l10n.sshGrantWarning),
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
      if (accepted != true) return;
    }
    setState(() => saving = true);
    try {
      await ref
          .read(sshAuthorityServiceProvider)
          .setGrant(
            conversationId: widget.conversationId,
            targetId: target.id,
            granted: grant,
          );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiAsyncDependencyDegraded,
        fields: {
          'entityKind': LogValue.token('ssh_grant_change'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.sshUnavailable);
      }
    } finally {
      if (mounted) {
        setState(() {
          saving = false;
          _state = _load();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return FutureBuilder<(List<SshTargetDefinition>, Set<String>)>(
      future: _state,
      builder: (context, snapshot) {
        if (!snapshot.hasData && !snapshot.hasError) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          AppLogger.instance.event(
            LogEvents.uiSectionUnavailable,
            fields: {
              'entityKind': LogValue.token('ssh_grants_load'),
              'errorRuntimeType': LogValue.errorType(snapshot.error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: snapshot.error,
          );
          return Text(l10n.sshUnavailable);
        }
        final (targets, grants) = snapshot.data!;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.sshGrantChat,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: AppSpacing.s),
            Text(l10n.sshGrantWarning),
            for (final target in targets)
              SwitchListTile(
                title: Text(target.label),
                subtitle: Text('${target.username}@${target.host}'),
                value: grants.contains(target.id),
                onChanged: saving ? null : (value) => _change(target, value),
              ),
          ],
        );
      },
    );
  }
}

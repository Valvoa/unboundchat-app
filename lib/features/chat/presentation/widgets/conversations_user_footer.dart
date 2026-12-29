// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/supabase_providers.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../services/sync/sync_service.dart' show SyncState;
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/logged_detail.dart';
import '../../../settings/presentation/widgets/sync_sections/sync_status_header.dart'
    show syncPresentationLabel;
import '../../../../shared/widgets/open_rail/sync_dot.dart';
import '../../../settings/presentation/widgets/sync_auth_dialog.dart';

/// Bottom bar of the conversations list page: user identity (signed in /
/// signed out) + sync-state dot + settings shortcut. Routes both
/// [onSettings] and [onSyncSettings] up to the screen so navigation lives
/// in one place.
class ConversationsUserFooter extends ConsumerWidget {
  final VoidCallback onSettings;
  final VoidCallback onSyncSettings;

  const ConversationsUserFooter({
    super.key,
    required this.onSettings,
    required this.onSyncSettings,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final user = ref.watch(currentUserProvider);
    final signedIn = user != null;

    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(color: context.chroma.borderSubtle, width: 1),
          ),
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: 10,
        ),
        // At least the 44 px touch height; taller when large text needs the
        // room for the account name and email.
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              Expanded(
                child: signedIn
                    ? _SignedInBlock(user: user)
                    : _SignedOutBlock(label: l10n.signIn),
              ),
              const SizedBox(width: AppSpacing.s),
              _SyncDot(onTap: onSyncSettings),
              const SizedBox(width: AppSpacing.xs),
              Interactive(
                style: InteractiveStyle.iconGhost,
                size: const Size.square(44),
                onTap: onSettings,
                semanticLabel: l10n.settings,
                child: const Icon(AppIcons.settingsOutlined, size: 18),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SignedInBlock extends StatelessWidget {
  final User user;
  const _SignedInBlock({required this.user});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final email = user.email ?? '';
    final metaName =
        (user.userMetadata?['full_name'] ??
                user.userMetadata?['name'] ??
                user.userMetadata?['displayName'])
            as String?;
    final displayName = (metaName != null && metaName.trim().isNotEmpty)
        ? metaName.trim()
        : (email.isNotEmpty ? email.split('@').first : l10n.anonymousAccount);
    final initial = displayName.isNotEmpty
        ? displayName.characters.first.toUpperCase()
        : 'U';

    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: context.chroma.accentContainer,
            shape: BoxShape.circle,
            border: Border.all(color: context.chroma.accentBorder),
          ),
          alignment: Alignment.center,
          child: Text(
            initial,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              color: context.chroma.accentInk,
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  color: context.chroma.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.2,
                ),
              ),
              if (email.isNotEmpty)
                Text(
                  email,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    color: context.chroma.textTertiary,
                    fontSize: 11,
                    height: 1.3,
                  ),
                ),
            ],
          ),
        ),
        if (email.isNotEmpty) ...[
          const SizedBox(width: AppSpacing.xs),
          Interactive(
            key: const ValueKey('conversations-account-email-copy'),
            style: InteractiveStyle.iconGhost,
            size: const Size.square(44),
            onTapAsync: () => _copyEmail(context, email, l10n),
            semanticLabel: l10n.anonEmailCopyButton,
            child: const Icon(AppIcons.copy, size: 18),
          ),
        ],
      ],
    );
  }

  Future<void> _copyEmail(
    BuildContext context,
    String email,
    AppLocalizations l10n,
  ) async {
    await Clipboard.setData(ClipboardData(text: email));
    if (!context.mounted) return;
    AppFeedback.success(context, l10n.anonEmailCopiedSnackbar);
  }
}

class _SignedOutBlock extends StatelessWidget {
  final String label;
  const _SignedOutBlock({required this.label});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => SyncAuthDialog.show(context),
        child: SizedBox(
          height: 44,
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: context.chroma.accentContainer,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: context.chroma.accentBorder,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  AppIcons.login,
                  size: 16,
                  color: context.chroma.accent,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      color: context.chroma.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SyncDot extends ConsumerStatefulWidget {
  final VoidCallback onTap;
  const _SyncDot({required this.onTap});

  @override
  ConsumerState<_SyncDot> createState() => _SyncDotState();
}

class _SyncDotState extends ConsumerState<_SyncDot> {
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final statusAsync = ref.watch(syncPresentationStatusProvider);
    final status = statusAsync.value;
    final engineBusy = status?.state == SyncState.syncing;
    final tooltip = status == null
        ? statusAsync.hasError
              ? l10n.syncError
              : l10n.checkingSyncStatus
        : syncPresentationLabel(l10n, status);
    final color =
        status?.presentationReadiness == SyncPresentationReadiness.locked
        ? context.chroma.warning
        : switch (status?.state) {
            SyncState.syncing => context.chroma.warning,
            SyncState.error =>
              (status?.isQuarantineOnly ?? false)
                  ? context.chroma.warning
                  : context.chroma.danger,
            SyncState.idle =>
              (status?.pendingChanges ?? 0) > 0
                  ? context.chroma.warning
                  : context.chroma.success,
            _ => context.chroma.textDisabled,
          };

    final dot = Tooltip(
      message: tooltip,
      child: Interactive(
        style: InteractiveStyle.iconGhost,
        onTap: widget.onTap,
        semanticLabel: tooltip,
        size: const Size.square(44),
        child: Center(
          child: SyncDot(color: color, pulsing: engineBusy),
        ),
      ),
    );
    final technicalError =
        statusAsync.value?.state == SyncState.error &&
            !(statusAsync.value?.isQuarantineOnly ?? false)
        ? statusAsync.value?.errorMessage
        : null;
    return technicalError != null && technicalError.isNotEmpty
        ? LoggedDetail(
            detail: technicalError,
            event: LogEvents.syncFooterStatusReportedObserved,
            sourceFailureRef: status?.diagnosticFailureRef,
            child: dot,
          )
        : dot;
  }
}

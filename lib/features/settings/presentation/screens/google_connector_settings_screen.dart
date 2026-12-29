// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../features/connectors/domain/google_connector_consent_plan.dart';
import '../../../../features/connectors/domain/google_connector_scope_registry.dart';
import '../../../../features/connectors/presentation/google_connector_consent_l10n.dart';
import '../../../../features/connectors/presentation/google_connector_settings_controller.dart';
import '../../../../features/connectors/presentation/google_connector_status_l10n.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../widgets/dialog_primitives.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';

class GoogleConnectorSettingsScreen extends ConsumerWidget {
  const GoogleConnectorSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    if (!ref.watch(googleConnectorAvailableProvider)) {
      return SettingsScaffold(
        title: l10n.googleConnectorSettingsTitle,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(l10n.googleConnectorAuthUnavailable),
        ),
      );
    }
    final snapshot = ref.watch(googleConnectorSettingsSnapshotProvider);
    final actionState = ref.watch(googleConnectorSettingsControllerProvider);

    return SettingsScaffold(
      title: l10n.googleConnectorSettingsTitle,
      child: snapshot.when(
        data: (data) => _GoogleConnectorSettingsBody(
          snapshot: data,
          actionState: actionState,
        ),
        loading: () => _LoadingBody(l10n: l10n),
        error: (error, _) {
          AppLogger.instance.event(
            LogEvents.uiSectionUnavailable,
            fields: {
              'entityKind': LogValue.token('google_connector_settings_screen'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: error,
          );
          return _ErrorBody(l10n: l10n);
        },
      ),
    );
  }
}

class _GoogleConnectorSettingsBody extends ConsumerWidget {
  const _GoogleConnectorSettingsBody({
    required this.snapshot,
    required this.actionState,
  });

  final GoogleConnectorSettingsSnapshot snapshot;
  final GoogleConnectorSettingsActionState actionState;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final bottomPadding = 24 + MediaQuery.of(context).padding.bottom;

    return ListView(
      padding: EdgeInsets.only(top: AppSpacing.s, bottom: bottomPadding),
      children: [
        SectionHeader(label: l10n.status),
        Semantics(
          label: l10n.googleConnectorStatusSemantic,
          child: StateCard(
            icon: snapshot.hasAccounts
                ? AppIcons.checkCircle
                : AppIcons.warning,
            tone: snapshot.hasAccounts ? StateCardTone.ok : StateCardTone.warn,
            title: snapshot.hasAccounts
                ? snapshot.accountDisplayLabel ??
                      l10n.googleConnectorAccountFallback
                : googleConnectorStatusLabel(l10n, snapshot.status),
            subtitle: snapshot.hasAccounts
                ? googleConnectorStatusLabel(l10n, snapshot.status)
                : _accountSubtitle(l10n, snapshot),
            trailing: snapshot.hasAccounts
                ? actionState.isBusy
                      ? const _SmallProgress()
                      : Builder(
                          builder: (buttonContext) => IconButton(
                            tooltip: l10n.googleConnectorRefreshSemantic,
                            onPressed: () {
                              PixelFx.burstAt(
                                context,
                                target: buttonContext,
                                spec: PixelBurst.settingsRefresh,
                              );
                              _refreshMetadata(context, ref);
                            },
                            icon: const Icon(AppIcons.refresh),
                          ),
                        )
                : actionState.isBusy
                ? const _SmallProgress()
                : TextButton(
                    onPressed: snapshot.canConnect
                        ? () => _confirmConnect(context, ref, reconnect: false)
                        : null,
                    child: Text(l10n.googleConnectorConnect),
                  ),
          ),
        ),
        if (snapshot.hasAccounts)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 20, 0),
            child: Wrap(
              spacing: AppSpacing.m,
              runSpacing: 4,
              children: [
                Text(
                  _familiesText(l10n, snapshot.grantedProducts),
                  style: AppTypography.mono.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
                Text(
                  _accountSubtitle(l10n, snapshot),
                  style: AppTypography.mono.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
                Text(
                  snapshot.lastRefreshAt == null
                      ? l10n.googleConnectorNeverRefreshed
                      : l10n.googleConnectorLastRefresh(
                          _formatDateTime(snapshot.lastRefreshAt!.toLocal()),
                        ),
                  style: AppTypography.mono.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        SectionHeader(label: l10n.googleConnectorAgentAccessSection),
        SettingsCard(
          children: [
            for (final product in GoogleConnectorProduct.values)
              _productAccessRow(context, ref, l10n, product),
          ],
        ),
        if (!snapshot.canConnect) ...[
          SectionHeader(label: l10n.googleConnectorActionsSection),
          SettingsCard(
            children: [
              SettingsRow(
                icon: AppIcons.refresh,
                title: actionState.isBusy
                    ? l10n.googleConnectorActionInProgress
                    : l10n.googleConnectorReconnect,
                subtitle: l10n.googleConnectorScopeBody,
                trailing: actionState.isBusy ? const _SmallProgress() : null,
                onTap: actionState.isBusy
                    ? null
                    : () => _confirmConnect(context, ref, reconnect: true),
                semanticLabel: l10n.googleConnectorReconnectSemantic,
              ),
              SettingsRow(
                icon: AppIcons.linkOff,
                iconColor: context.chroma.danger,
                titleColor: context.chroma.danger,
                title: l10n.googleConnectorDisconnect,
                subtitle: l10n.googleConnectorDisconnectBody,
                trailing: actionState.isBusy ? const _SmallProgress() : null,
                onTap: actionState.isBusy || !snapshot.canDisconnect
                    ? null
                    : () => _confirmDisconnect(context, ref),
                semanticLabel: l10n.googleConnectorDisconnectSemantic,
              ),
            ],
          ),
        ],
        SectionHeader(label: l10n.privacy),
        SettingsCard(
          children: [
            _InfoBlock(
              icon: AppIcons.security,
              title: l10n.googleConnectorPrivacyTitle,
              body: l10n.googleConnectorPrivacyBody,
            ),
          ],
        ),
        SectionHeader(label: l10n.googleConnectorScopeTitle),
        SettingsCard(
          children: [
            _InfoBlock(
              icon: AppIcons.link,
              title: l10n.googleConnectorScopeTitle,
              body: l10n.googleConnectorScopeBody,
              semanticLabel: l10n.googleConnectorScopeDetailsSemantic,
            ),
          ],
        ),
      ],
    );
  }

  Widget _productAccessRow(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations l10n,
    GoogleConnectorProduct product,
  ) {
    final access =
        snapshot.productAccess[product] ??
        const GoogleConnectorProductAccess(
          readGranted: false,
          writeGranted: false,
          writeSupported: false,
        );
    final knownEventsOnly =
        product == GoogleConnectorProduct.calendar &&
        snapshot.calendarKnownEventsOnly;
    final accessLabel = knownEventsOnly
        ? l10n.googleConnectorAccessKnownEventsOnly
        : !access.readGranted
        ? l10n.googleConnectorAccessNone
        : access.writeGranted
        ? l10n.googleConnectorAccessReadWrite
        : l10n.googleConnectorAccessReadOnly;
    final canGrantWrite =
        snapshot.hasAccounts &&
        access.writeSupported &&
        !access.writeGranted &&
        !actionState.isBusy;
    final productLabel = googleConnectorProductLabel(l10n, product);
    final reconnectForDiscovery = knownEventsOnly && access.writeGranted;
    final accessDescription = '$productLabel: $accessLabel';
    final writeLabel = l10n.googleConnectorEnableWriteSemantic(productLabel);
    final discoveryHint = l10n.googleConnectorCalendarListMissingSubtitle;
    return SettingsRow(
      icon: _productIcon(product),
      title: productLabel,
      subtitle: reconnectForDiscovery
          ? discoveryHint
          : canGrantWrite
          ? l10n.googleConnectorEnableWriteAction
          : null,
      subtitleMaxLines: reconnectForDiscovery ? null : 2,
      rightText: accessLabel,
      showChevron: canGrantWrite,
      onTap: canGrantWrite
          ? () => _confirmGrantWrite(context, ref, product)
          : null,
      semanticLabel: reconnectForDiscovery
          ? '$accessDescription. $discoveryHint'
          : canGrantWrite
          ? knownEventsOnly
                ? '$writeLabel. $accessDescription'
                : writeLabel
          : accessDescription,
    );
  }

  Future<void> _confirmGrantWrite(
    BuildContext context,
    WidgetRef ref,
    GoogleConnectorProduct product,
  ) async {
    final controller = ref.read(
      googleConnectorSettingsControllerProvider.notifier,
    );
    final plan = await controller.prepareConsent(
      targetAccount: snapshot.primaryAccount,
      writeProduct: product,
    );
    if (!context.mounted) return;
    if (plan == null) {
      _showActionResult(
        context,
        GoogleConnectorSettingsActionResult.failed,
        reconnect: false,
      );
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final consentCopies = _consentCopies(l10n, [
      for (final operation in plan.requestedOperations)
        if (operation.product == product &&
            operation.requiresUserInitiatedWriteOrSend)
          operation,
      for (final operation in plan.newlyRequested)
        if (!operation.requiresUserInitiatedWriteOrSend) operation,
    ]);
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: AppIcons.link,
        title: consentCopies.first.title,
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppCallout(
              tone: CalloutTone.info,
              icon: AppIcons.infoOutline,
              title: l10n.googleConnectorPrivacyTitle,
              message: l10n.googleConnectorPrivacyBody,
            ),
            const SizedBox(height: AppSpacing.m),
            // The dialog title already carries the write consent title, so
            // only the per-operation bodies are listed here.
            _ConsentCopyList(copies: consentCopies, showTitles: false),
            const SizedBox(height: AppSpacing.m),
            _ConsentAccountNote(plan: plan),
            if (plan.retainedWrites.isNotEmpty)
              _ConsentSection(
                heading: l10n.googleConnectorConsentAlreadyAllowedSection,
                copies: _consentCopies(l10n, plan.retainedWrites),
                note: l10n.googleConnectorConsentRenewWritesNote,
              ),
          ],
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          AppDialogButton(
            label: l10n.googleConnectorEnableWriteAction,
            icon: AppIcons.link,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final result = await controller.grantWriteAccess(product, plan);
    if (!context.mounted) return;
    if (result == GoogleConnectorSettingsActionResult.success) {
      AppFeedback.success(context, l10n.googleConnectorWriteGrantSuccess);
      return;
    }
    _showActionResult(context, result, reconnect: false);
  }

  Future<void> _confirmConnect(
    BuildContext context,
    WidgetRef ref, {
    required bool reconnect,
  }) async {
    final controller = ref.read(
      googleConnectorSettingsControllerProvider.notifier,
    );
    final plan = await controller.prepareConsent(
      targetAccount: snapshot.primaryAccount,
    );
    if (!context.mounted) return;
    if (plan == null) {
      _showActionResult(
        context,
        GoogleConnectorSettingsActionResult.failed,
        reconnect: reconnect,
      );
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: AppIcons.link,
        title: l10n.googleConnectorScopeTitle,
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppCallout(
              tone: CalloutTone.info,
              icon: AppIcons.infoOutline,
              title: l10n.googleConnectorPrivacyTitle,
              message: l10n.googleConnectorPrivacyBody,
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.googleConnectorScopeBody,
              style: _consentIntroStyle(context),
            ),
            const SizedBox(height: AppSpacing.m),
            if (reconnect) _ConsentAccountNote(plan: plan),
            Semantics(
              label: l10n.googleConnectorScopeDetailsSemantic,
              child: reconnect
                  ? _ReconnectConsentSections(plan: plan)
                  : _ConsentCopyList(
                      copies: _consentCopies(l10n, plan.requestedOperations),
                    ),
            ),
          ],
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          AppDialogButton(
            label: reconnect
                ? l10n.googleConnectorReconnect
                : l10n.googleConnectorConnect,
            icon: AppIcons.link,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final result = reconnect
        ? await controller.reconnect(plan)
        : await controller.connect(plan);
    if (!context.mounted) return;
    _showActionResult(context, result, reconnect: reconnect);
  }

  Future<void> _confirmDisconnect(BuildContext context, WidgetRef ref) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: AppIcons.linkOff,
        iconColor: context.chroma.danger,
        title: l10n.googleConnectorDisconnectTitle,
        body: Text(
          l10n.googleConnectorDisconnectBody,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 13,
            color: context.chroma.textSecondary,
            height: 1.45,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          AppDialogButton(
            label: l10n.googleConnectorDisconnectConfirm,
            icon: AppIcons.linkOff,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final result = await ref
        .read(googleConnectorSettingsControllerProvider.notifier)
        .disconnect();
    if (!context.mounted) return;
    _showActionResult(context, result, reconnect: false, disconnect: true);
  }

  Future<void> _refreshMetadata(BuildContext context, WidgetRef ref) async {
    final result = await ref
        .read(googleConnectorSettingsControllerProvider.notifier)
        .refreshMetadata();
    if (!context.mounted) return;
    if (result == GoogleConnectorSettingsActionResult.success) {
      AppFeedback.success(context, AppLocalizations.of(context)!.complete);
      return;
    }
    _showActionResult(context, result, reconnect: false);
  }

  void _showActionResult(
    BuildContext context,
    GoogleConnectorSettingsActionResult result, {
    required bool reconnect,
    bool disconnect = false,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final message = switch (result) {
      GoogleConnectorSettingsActionResult.success =>
        disconnect
            ? l10n.googleConnectorDisconnectSuccess
            : reconnect
            ? l10n.googleConnectorReconnectSuccess
            : l10n.googleConnectorConnectSuccess,
      GoogleConnectorSettingsActionResult.cancelled =>
        l10n.googleConnectorAuthCancelled,
      GoogleConnectorSettingsActionResult.unavailable =>
        l10n.googleConnectorAuthUnavailable,
      GoogleConnectorSettingsActionResult.accountMismatch =>
        l10n.googleConnectorAuthAccountMismatch,
      GoogleConnectorSettingsActionResult.partialGrant =>
        l10n.googleConnectorAuthPartialGrant,
      GoogleConnectorSettingsActionResult.failed =>
        l10n.googleConnectorAuthFailed,
    };
    switch (result) {
      case GoogleConnectorSettingsActionResult.success:
        AppFeedback.success(context, message);
      case GoogleConnectorSettingsActionResult.cancelled:
        AppFeedback.info(context, message);
      case GoogleConnectorSettingsActionResult.unavailable:
      case GoogleConnectorSettingsActionResult.accountMismatch:
      case GoogleConnectorSettingsActionResult.partialGrant:
        AppFeedback.warning(context, message);
      case GoogleConnectorSettingsActionResult.failed:
        AppFeedback.error(context, message);
    }
  }
}

class _LoadingBody extends StatelessWidget {
  const _LoadingBody({required this.l10n});

  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      children: [
        SectionHeader(label: l10n.status),
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.accountCircle,
              title: l10n.googleConnectorAccountTitle,
              subtitle: l10n.loading,
              trailing: const _SmallProgress(),
              showChevron: false,
            ),
          ],
        ),
      ],
    );
  }
}

class _ErrorBody extends StatelessWidget {
  const _ErrorBody({required this.l10n});

  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      children: [
        SectionHeader(label: l10n.status),
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.warning,
              iconColor: context.chroma.danger,
              titleColor: context.chroma.danger,
              title: l10n.googleConnectorAuthFailed,
              subtitle: l10n.googleConnectorDisconnectedSubtitle,
              showChevron: false,
            ),
          ],
        ),
      ],
    );
  }
}

class _InfoBlock extends StatelessWidget {
  const _InfoBlock({
    required this.icon,
    required this.title,
    required this.body,
    this.semanticLabel,
  });

  final IconData icon;
  final String title;
  final String body;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: BorderRadius.circular(AppRadius.s),
              border: Border.all(color: context.chroma.borderSubtle),
            ),
            child: Icon(icon, size: 16, color: context.chroma.accent),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: context.chroma.textTertiary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    if (semanticLabel == null) return content;
    return Semantics(label: semanticLabel, child: content);
  }
}

class _ConsentAccountNote extends StatelessWidget {
  const _ConsentAccountNote({required this.plan});

  final GoogleConnectorConsentPlan plan;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final label = plan.targetAccountLabel;
    return Text(
      label == null
          ? l10n.googleConnectorConsentAccountNoteUnnamed
          : l10n.googleConnectorConsentAccountNote(label),
      style: _consentIntroStyle(context),
    );
  }
}

class _ReconnectConsentSections extends StatelessWidget {
  const _ReconnectConsentSections({required this.plan});

  final GoogleConnectorConsentPlan plan;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (plan.newlyRequested.isNotEmpty)
          _ConsentSection(
            heading: l10n.googleConnectorConsentNewSection,
            copies: _consentCopies(l10n, plan.newlyRequested),
          ),
        if (plan.alreadyAllowed.isNotEmpty)
          _ConsentSection(
            heading: l10n.googleConnectorConsentAlreadyAllowedSection,
            copies: _consentCopies(l10n, plan.alreadyAllowed),
            note: plan.retainedWrites.isEmpty
                ? null
                : l10n.googleConnectorConsentRenewWritesNote,
          ),
      ],
    );
  }
}

class _ConsentSection extends StatelessWidget {
  const _ConsentSection({
    required this.heading,
    required this.copies,
    this.note,
  });

  final String heading;
  final List<GoogleConnectorConsentCopy> copies;
  final String? note;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.m),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            container: true,
            header: true,
            child: Text(heading, style: _consentHeadingStyle(context)),
          ),
          const SizedBox(height: AppSpacing.s),
          if (note case final text?) ...[
            Text(text, style: _consentBodyStyle(context)),
            const SizedBox(height: AppSpacing.s),
          ],
          _ConsentCopyList(copies: copies),
        ],
      ),
    );
  }
}

List<GoogleConnectorConsentCopy> _consentCopies(
  AppLocalizations l10n,
  Iterable<GoogleConnectorOperation> operations,
) => [
  for (final operation in operations)
    googleConnectorConsentCopy(l10n, operation),
];

TextStyle _consentIntroStyle(BuildContext context) => TextStyle(
  fontFamily: AppTypography.fontFamily,
  fontSize: 13,
  color: context.chroma.textSecondary,
  height: 1.45,
);

TextStyle _consentHeadingStyle(BuildContext context) => TextStyle(
  fontFamily: AppTypography.fontFamily,
  fontSize: 12.5,
  fontWeight: FontWeight.w600,
  color: context.chroma.textPrimary,
  height: 1.3,
);

TextStyle _consentBodyStyle(BuildContext context) => TextStyle(
  fontFamily: AppTypography.fontFamily,
  fontSize: 12,
  color: context.chroma.textTertiary,
  height: 1.45,
);

/// Renders consent copy entries, grouping consecutive entries that share a
/// title (multiple operations of the same product and access class) so the
/// title appears once with each operation's body beneath it.
class _ConsentCopyList extends StatelessWidget {
  const _ConsentCopyList({required this.copies, this.showTitles = true});

  final List<GoogleConnectorConsentCopy> copies;
  final bool showTitles;

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    String? lastTitle;
    for (final copy in copies) {
      if (showTitles && copy.title != lastTitle) {
        children.add(
          Padding(
            padding: EdgeInsets.only(
              top: children.isEmpty ? 0 : AppSpacing.m,
              bottom: 4,
            ),
            child: Text(copy.title, style: _consentHeadingStyle(context)),
          ),
        );
        lastTitle = copy.title;
      }
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(copy.body, style: _consentBodyStyle(context)),
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    );
  }
}

class _SmallProgress extends StatelessWidget {
  const _SmallProgress();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 18,
      height: 18,
      child: CircularProgressIndicator(
        strokeWidth: 2,
        color: context.chroma.accent,
      ),
    );
  }
}

String _accountSubtitle(
  AppLocalizations l10n,
  GoogleConnectorSettingsSnapshot snapshot,
) {
  if (!snapshot.hasAccounts) return l10n.googleConnectorDisconnectedSubtitle;
  final label = snapshot.accountDisplayLabel;
  if (label == null) return l10n.googleConnectorAccountFallback;
  return l10n.googleConnectorConnectedAs(label);
}

String _familiesText(
  AppLocalizations l10n,
  Set<GoogleConnectorProduct> products,
) {
  if (products.isEmpty) return l10n.googleConnectorNoGrantedFamilies;
  final ordered = GoogleConnectorProduct.values
      .where(products.contains)
      .map((product) => googleConnectorProductLabel(l10n, product))
      .toList(growable: false);
  return ordered.join(', ');
}

String _formatDateTime(DateTime date) {
  return '${date.year}-${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')} '
      '${date.hour.toString().padLeft(2, '0')}:'
      '${date.minute.toString().padLeft(2, '0')}';
}

IconData _productIcon(GoogleConnectorProduct product) {
  return switch (product) {
    GoogleConnectorProduct.drive => AppIcons.insertDriveFile,
    GoogleConnectorProduct.gmail => AppIcons.emailOutlined,
    GoogleConnectorProduct.calendar => AppIcons.calendarToday,
    GoogleConnectorProduct.contacts => AppIcons.personOutline,
  };
}

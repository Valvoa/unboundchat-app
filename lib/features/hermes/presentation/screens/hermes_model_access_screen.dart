// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../widgets/model_access_picker.dart';

/// One way this agent can reach a model, as its connector reports it.
/// Never carries a secret.
@immutable
class ConnectedModelAccess {
  const ConnectedModelAccess({
    required this.provider,
    required this.subscription,
    this.model,
    this.isDefault = false,
  });

  final ModelProvider provider;
  final bool subscription;

  /// The model Hermes uses with this provider, when it reports one.
  final String? model;
  final bool isDefault;
}

enum _AccessAction { makeDefault, remove }

/// Settings → Hermes → an encrypted agent → AI model.
///
/// Open Rail settings page: the connected providers in one card, the default
/// tagged, actions in each row's overflow menu, then "Add model access".
class HermesModelAccessScreen extends StatelessWidget {
  const HermesModelAccessScreen({
    required this.connected,
    required this.onAdd,
    required this.onMakeDefault,
    required this.onRemove,
    this.busy = false,
    this.problem,
    this.warning = false,
    this.loaded = true,
    this.statusError,
    super.key,
  });

  final List<ConnectedModelAccess> connected;
  final VoidCallback onAdd;
  final ValueChanged<ModelProvider> onMakeDefault;
  final ValueChanged<ModelProvider> onRemove;
  final bool busy;
  final String? problem;
  final bool warning;
  final bool loaded;
  final Widget? statusError;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l.hermesModelAccessTitle,
      child: ListView(
        key: const ValueKey('hermes-model-access-scroll'),
        padding: EdgeInsets.only(
          top: AppSpacing.l,
          bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          if (statusError != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: statusError!,
            ),
          if (problem != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AppCallout(
                tone: warning ? CalloutTone.warning : CalloutTone.error,
                icon: AppIcons.errorOutline,
                message: problem!,
              ),
            ),
          if (loaded && connected.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AppCallout(
                key: const ValueKey('hermes-model-access-empty'),
                tone: CalloutTone.warning,
                icon: AppIcons.warningAmber,
                message: l.hermesModelEmpty,
              ),
            )
          else if (connected.isNotEmpty) ...[
            SectionHeader(label: l.hermesModelConnected),
            SettingsCard(
              children: [
                for (final access in connected)
                  SettingsRow(
                    key: ValueKey('hermes-model-access-${access.provider.id}'),
                    icon: access.subscription ? AppIcons.person : AppIcons.key,
                    title: access.provider.name,
                    subtitle: _subtitle(l, access),
                    showChevron: false,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (access.isDefault)
                          CapabilityTag(
                            label: l.hermesModelDefault,
                            variant: CapabilityTagVariant.accent,
                          ),
                        _actions(l, access),
                      ],
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.m),
          SettingsCard(
            children: [
              SettingsRow(
                key: const ValueKey('hermes-model-access-add'),
                icon: AppIcons.add,
                title: l.hermesModelAdd,
                enabled: !busy,
                onTap: onAdd,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.m),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Text(
              l.modelAccessPrivacy,
              style: AppTypography.note.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _subtitle(AppLocalizations l, ConnectedModelAccess access) {
    final kind = access.subscription
        ? l.hermesModelSubscription
        : l.hermesModelApiKey;
    return switch (access.model) {
      final model? => '$kind · $model',
      null => kind,
    };
  }

  Widget _actions(AppLocalizations l, ConnectedModelAccess access) =>
      PopupMenuButton<_AccessAction>(
        key: ValueKey('hermes-model-access-actions-${access.provider.id}'),
        tooltip: l.options,
        enabled: !busy,
        style: IconButton.styleFrom(
          minimumSize: const Size(44, 44),
          visualDensity: VisualDensity.standard,
        ),
        onSelected: (action) => switch (action) {
          _AccessAction.makeDefault => onMakeDefault(access.provider),
          _AccessAction.remove => onRemove(access.provider),
        },
        itemBuilder: (_) => [
          if (!access.isDefault)
            PopupMenuItem(
              value: _AccessAction.makeDefault,
              child: Text(l.hermesModelUseByDefault),
            ),
          PopupMenuItem(
            value: _AccessAction.remove,
            child: Text(l.hermesModelRemove),
          ),
        ],
      );
}

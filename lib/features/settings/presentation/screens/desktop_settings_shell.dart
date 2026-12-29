// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/navigation/navigation_diagnostics.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../shared/widgets/open_rail/rail_indicator.dart';
import '../../../../services/settings/dev_mode_provider.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_providers.dart';
import '../widgets/sections/about_section.dart';
import '../widgets/sections/account_section.dart';
import '../widgets/sections/api_keys_section.dart';
import '../widgets/sections/appearance_section.dart';
import '../widgets/sections/chat_section.dart';
import '../widgets/sections/model_routing_section.dart';
import '../widgets/sections/notifications_section.dart';
import '../widgets/sections/connectors_section.dart';
import '../widgets/sections/danger_zone_section.dart';
import '../widgets/sections/data_section.dart';
import '../widgets/sections/security_privacy_section.dart';
import '../widgets/sections/support_section.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_footer.dart';
import '../widgets/settings_profile_card.dart';
import '../widgets/settings_scaffold.dart';

/// Category routed by the desktop settings shell. Used both as the rail
/// entry identifier and to drive the per-category content switch in
/// [_DesktopSettingsCategoryPage].
enum SettingsCategory {
  account,
  ai,
  connectors,
  chat,
  notifications,
  appearance,
  data,
  security,
  support,
  about,
  danger,
}

/// Desktop split-shell for settings: a 240 px category rail on the left
/// drives a nested Navigator on the right. Rendered in place of the
/// mobile [SettingsScreen] hub when launched from the desktop chat
/// sidebar.
class DesktopSettingsShell extends ConsumerStatefulWidget {
  final SettingsCategory initialCategory;
  final WidgetBuilder? initialPaneBuilder;

  /// When this shell is opened as a blocking setup flow (for example "add an
  /// API key before starting a chat"), a successful result from the initial
  /// pane should close the whole settings shell and return that result to the
  /// caller. Normal settings shortcuts keep the shell open.
  final bool closeOnInitialPaneResult;

  const DesktopSettingsShell({
    super.key,
    this.initialCategory = SettingsCategory.account,
    this.initialPaneBuilder,
    this.closeOnInitialPaneResult = false,
  });

  @override
  ConsumerState<DesktopSettingsShell> createState() =>
      _DesktopSettingsShellState();
}

class _DesktopSettingsShellState extends ConsumerState<DesktopSettingsShell> {
  late SettingsCategory _selected;
  GlobalKey<NavigatorState> _paneNavKey = GlobalKey<NavigatorState>();
  DiagnosticNavigationObserver _paneObserver = DiagnosticNavigationObserver(
    'desktop_settings',
  );
  bool _initialPanePushed = false;
  bool _leavingPane = false;

  @override
  void initState() {
    super.initState();
    _selected = widget.initialCategory;
    if (widget.initialPaneBuilder != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _pushInitialPane());
    }
  }

  Future<void> _pushInitialPane() async {
    if (_initialPanePushed || !mounted) return;
    final builder = widget.initialPaneBuilder;
    final navigator = _paneNavKey.currentState;
    if (builder == null) return;
    if (navigator == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _pushInitialPane());
      return;
    }

    _initialPanePushed = true;
    // A category switch disposes this navigator. Its pending route result then
    // has no consumer; the newly selected category owns the replacement pane.
    final result = await navigator.push<dynamic>(
      platformPageRoute(
        settings: const RouteSettings(name: 'desktop-settings-initial-pane'),
        builder: builder,
      ),
    );

    if (!mounted) return;
    if (widget.closeOnInitialPaneResult && result != null) {
      Navigator.of(context).pop(result);
    }
  }

  Future<void> _leavePane(VoidCallback onLeave) async {
    if (_leavingPane) return;
    _leavingPane = true;
    final navigator = _paneNavKey.currentState;
    final observer = _paneObserver;
    try {
      while (navigator != null && observer.depth > 1) {
        final depth = observer.depth;
        await navigator.maybePop();
        if (!mounted || navigator != _paneNavKey.currentState) return;
        // maybePop also returns true when PopScope vetoes the pop. Leave the
        // detail mounted so its existing confirmation owns the decision.
        if (observer.depth >= depth) {
          AppLogger.instance.event(
            LogEvents.uiActionAbandoned,
            fields: {
              'entityKind': LogValue.token('desktop_settings_navigation'),
              'state': LogValue.token('blocked'),
              'depth': LogValue.count(observer.depth),
            },
          );
          return;
        }
      }
      if (mounted) onLeave();
    } finally {
      _leavingPane = false;
    }
  }

  void _selectCategory(SettingsCategory cat) {
    unawaited(
      _leavePane(() {
        if (cat == _selected) return;
        setState(() {
          _selected = cat;
          // Replace the nested navigator so its first route belongs to this
          // category. Re-selecting it can then pop every detail page correctly.
          _paneNavKey = GlobalKey<NavigatorState>();
          _paneObserver = DiagnosticNavigationObserver('desktop_settings');
        });
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isDevMode = ref.watch(devModeProvider);

    return Scaffold(
      backgroundColor: context.chroma.canvas,
      body: Row(
        children: [
          SizedBox(
            width: AppLayout.settingsRail,
            child: _SettingsRail(
              selected: _selected,
              onSelected: _selectCategory,
              onClose: () =>
                  unawaited(_leavePane(() => Navigator.of(context).pop())),
              isDevMode: isDevMode,
              l10n: l10n,
            ),
          ),
          Expanded(
            child: ClipRect(
              child: NavigatorPopHandler<dynamic>(
                onPopWithResult: (result) {
                  // maybePop honors the detail's own unsaved-edit PopScope.
                  unawaited(_paneNavKey.currentState?.maybePop(result));
                },
                child: Navigator(
                  key: _paneNavKey,
                  observers: [_paneObserver],
                  onGenerateRoute: (RouteSettings settings) =>
                      platformPageRoute(
                        builder: (_) =>
                            _DesktopSettingsCategoryPage(category: _selected),
                      ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsRail extends StatelessWidget {
  const _SettingsRail({
    required this.selected,
    required this.onSelected,
    required this.onClose,
    required this.isDevMode,
    required this.l10n,
  });

  final SettingsCategory selected;
  final ValueChanged<SettingsCategory> onSelected;
  final VoidCallback onClose;
  final bool isDevMode;
  final AppLocalizations l10n;

  @override
  Widget build(BuildContext context) {
    final entries = <(_RailIcon, SettingsCategory, String)>[
      (_RailIcon.user, SettingsCategory.account, l10n.account),
      (_RailIcon.key, SettingsCategory.ai, l10n.aiApiKeys),
      (_RailIcon.link, SettingsCategory.connectors, l10n.connectors),
      (_RailIcon.chat, SettingsCategory.chat, l10n.chat),
      (
        _RailIcon.notifications,
        SettingsCategory.notifications,
        l10n.notifications,
      ),
      (_RailIcon.palette, SettingsCategory.appearance, l10n.appearance),
      (_RailIcon.database, SettingsCategory.data, l10n.data),
      (_RailIcon.lock, SettingsCategory.security, l10n.securityAndPrivacy),
      if (AppConfig.kTipJarEnabled)
        (_RailIcon.heart, SettingsCategory.support, l10n.settingsSupport),
      (_RailIcon.info, SettingsCategory.about, l10n.about),
    ];

    return Container(
      decoration: BoxDecoration(
        color: context.chroma.chrome,
        border: BorderDirectional(
          end: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      child: SafeArea(
        right: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(8, 8, 8, 4),
              child: Row(
                children: [
                  Interactive(
                    style: InteractiveStyle.iconGhost,
                    onTap: onClose,
                    semanticLabel: l10n.closeSettings,
                    child: Transform.flip(
                      flipX: Directionality.of(context) == TextDirection.rtl,
                      child: const Icon(AppIcons.arrowBack, size: 20),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      l10n.settings,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.sectionTitle.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                children: [
                  for (final (icon, cat, label) in entries)
                    _RailRow(
                      icon: icon,
                      label: label,
                      active: cat == selected,
                      onTap: () => onSelected(cat),
                    ),
                  const Divider(height: 24),
                  _RailRow(
                    icon: _RailIcon.warning,
                    label: l10n.dangerZone,
                    active: selected == SettingsCategory.danger,
                    danger: true,
                    onTap: () => onSelected(SettingsCategory.danger),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _RailIcon {
  user,
  key,
  link,
  chat,
  notifications,
  palette,
  database,
  lock,
  heart,
  info,
  warning,
}

class _RailRow extends StatelessWidget {
  const _RailRow({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    this.danger = false,
  });

  final _RailIcon icon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final bool danger;

  IconData _resolve() {
    switch (icon) {
      case _RailIcon.user:
        return AppIcons.personOutline;
      case _RailIcon.key:
        return AppIcons.key;
      case _RailIcon.link:
        return AppIcons.link;
      case _RailIcon.chat:
        return AppIcons.chatBubbleOutline;
      case _RailIcon.notifications:
        return AppIcons.notifications;
      case _RailIcon.palette:
        return AppIcons.palette;
      case _RailIcon.database:
        return AppIcons.storage;
      case _RailIcon.lock:
        return AppIcons.lock;
      case _RailIcon.heart:
        return AppIcons.celebration;
      case _RailIcon.info:
        return AppIcons.infoOutline;
      case _RailIcon.warning:
        return AppIcons.warning;
    }
  }

  @override
  Widget build(BuildContext context) {
    final fg = active
        ? (danger ? context.chroma.danger : context.chroma.accentInk)
        : (danger
              ? context.chroma.danger
              : context.chroma.textPrimary.withValues(alpha: 0.92));
    return Stack(
      children: [
        Interactive(
          style: InteractiveStyle.filter,
          active: active && !danger,
          onTap: onTap,
          semanticLabel: label,
          child: Container(
            decoration: danger && active
                ? BoxDecoration(
                    color: context.chroma.dangerContainer,
                    borderRadius: AppRadius.rS,
                  )
                : null,
            child: Row(
              children: [
                Icon(_resolve(), size: 18, color: fg),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.settingsTitle.copyWith(color: fg),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (danger) RailIndicator(active: active, color: context.chroma.danger),
      ],
    );
  }
}

class _DesktopSettingsCategoryPage extends ConsumerWidget {
  const _DesktopSettingsCategoryPage({required this.category});

  final SettingsCategory category;

  String _title(SettingsCategory c, AppLocalizations l10n) {
    switch (c) {
      case SettingsCategory.account:
        return l10n.account;
      case SettingsCategory.ai:
        return l10n.aiApiKeys;
      case SettingsCategory.connectors:
        return l10n.connectors;
      case SettingsCategory.chat:
        return l10n.chat;
      case SettingsCategory.notifications:
        return l10n.notifications;
      case SettingsCategory.appearance:
        return l10n.appearance;
      case SettingsCategory.data:
        return l10n.data;
      case SettingsCategory.security:
        return l10n.securityAndPrivacy;
      case SettingsCategory.support:
        return l10n.settingsSupport;
      case SettingsCategory.about:
        return l10n.about;
      case SettingsCategory.danger:
        return l10n.dangerZone;
    }
  }

  List<Widget> _content(
    SettingsCategory c, {
    required bool isDevMode,
    required bool isAuthenticated,
  }) {
    switch (c) {
      case SettingsCategory.account:
        // Subscription tile is hidden on Apple pure BYOK builds; the Account
        // page keeps the profile/sign-in card (cloud sync still needs it).
        return accountSectionTiles(showDevices: isAuthenticated);
      case SettingsCategory.ai:
        // API keys + model routing (P115): the helper-model tile left the
        // Chat section when it became an advanced concern.
        return [...apiKeysSectionTiles(), ...modelRoutingSectionTiles()];
      case SettingsCategory.connectors:
        return connectorsSectionTiles();
      case SettingsCategory.chat:
        return chatSectionTiles();
      case SettingsCategory.notifications:
        return notificationsSectionTiles();
      case SettingsCategory.appearance:
        return appearanceSectionTiles();
      case SettingsCategory.data:
        return dataSectionTiles(isDevMode: isDevMode);
      case SettingsCategory.security:
        return securityPrivacySectionTiles();
      case SettingsCategory.support:
        return supportSectionTiles();
      case SettingsCategory.about:
        return aboutSectionTiles();
      case SettingsCategory.danger:
        return dangerZoneSectionTiles();
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final isDevMode = ref.watch(devModeProvider);

    final tiles = _content(
      category,
      isDevMode: isDevMode,
      isAuthenticated: ref.watch(isSyncAuthenticatedProvider),
    );

    return SettingsScaffold(
      title: _title(category, l10n),
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
        children: [
          if (category == SettingsCategory.account) ...[
            const StaggeredReveal(index: 0, child: SettingsProfileCard()),
            const SizedBox(height: 12),
          ],
          if (tiles.isNotEmpty)
            StaggeredReveal(
              index: category == SettingsCategory.account ? 1 : 0,
              child: SettingsCard(children: tiles),
            ),
          if (category == SettingsCategory.about)
            const StaggeredReveal(index: 1, child: SettingsFooter()),
        ],
      ),
    );
  }
}

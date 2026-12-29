// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/config/app_icons.dart';
import '../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../chat/presentation/helpers/conversation_time_formatter.dart';

import '../../../core/config/spacing.dart';
import '../../../core/config/app_chroma.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../settings/presentation/widgets/settings_card.dart';
import '../../hermes/presentation/widgets/hermes_management_dialogs.dart';
import '../../settings/presentation/widgets/settings_scaffold.dart';
import '../application/devices_controller.dart';
import '../data/e2e_devices_provider.dart';
import '../data/add_code_availability_provider.dart';
import '../../../core/config/page_transitions.dart';
import 'add_code_page.dart';

/// Device identities are scoped to one pinned gateway in the current workspace.
class E2eDevicesPage extends ConsumerWidget {
  const E2eDevicesPage({required this.gatewayId, super.key});
  final String gatewayId;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final availability = ref.watch(addCodeAvailabilityProvider(gatewayId));
    return E2eDevicesScreen(
      controllerProvider: e2eDevicesControllerProvider(gatewayId),
      onAddCode:
          !availability.isLoading &&
              !availability.hasError &&
              availability.asData?.value == true
          ? () => Navigator.of(context).push<void>(
              platformPageRoute(
                builder: (_) => AddCodePage(binding: gatewayId),
              ),
            )
          : null,
    );
  }
}

/// Unknown/pending revocations keep the device visible until a signed rotation
/// and the connector's new-epoch result confirm removal.
class E2eDevicesScreen extends ConsumerStatefulWidget {
  const E2eDevicesScreen({
    required this.controllerProvider,
    this.onAddCode,
    this.now,
    super.key,
  });
  final NotifierProvider<E2eDevicesController, E2eDevicesState>
  controllerProvider;
  final DateTime Function()? now;
  final VoidCallback? onAddCode;
  @override
  ConsumerState<E2eDevicesScreen> createState() => _E2eDevicesScreenState();
}

class _E2eDevicesScreenState extends ConsumerState<E2eDevicesScreen>
    with WidgetsBindingObserver {
  late E2eDevicesController _controller;
  late Object _controllerScope;
  bool _initialRefreshPending = false;

  Timer? _refreshTimer, _expiryTimer;
  DateTime get _now => widget.now?.call() ?? DateTime.now();
  bool get _visible =>
      (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState ==
              AppLifecycleState.resumed) &&
      (ModalRoute.of(context)?.isCurrent ?? true);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleExpiry();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _visible) {
      _controller.refreshProfiles();
      setState(() {});
      _scheduleExpiry();
    }
  }

  void _scheduleExpiry({DateTime? after}) {
    _expiryTimer?.cancel();
    final now = _now;
    DateTime? next;
    for (final row in _controller.devices) {
      if (row.current || !row.presenceFresh || row.lastSeenAt == null) continue;
      for (final boundary in [
        row.lastSeenAt!.subtract(const Duration(minutes: 2)),
        row.lastSeenAt!.add(const Duration(minutes: 2, milliseconds: 1)),
      ]) {
        if (boundary.isAfter(now) &&
            (after == null || boundary.isAfter(after)) &&
            (next == null || boundary.isBefore(next))) {
          next = boundary;
        }
      }
    }
    if (next == null) return;
    final boundary = next;
    _expiryTimer = Timer(boundary.difference(now), () {
      if (!mounted) return;
      setState(() {});
      _scheduleExpiry(after: boundary);
    });
  }

  ProviderSubscription<E2eDevicesState>? _rowsSubscription;
  void _listenRows() {
    _rowsSubscription?.close();
    _rowsSubscription = ref.listenManual(widget.controllerProvider, (_, _) {
      _scheduleExpiry();
      // Preserve live rows when Riverpod pauses watch under TickerMode.
      if (mounted && !TickerMode.valuesOf(context).enabled) setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    _controller = ref.read(widget.controllerProvider.notifier);
    _controllerScope = _controller.operationScope;
    _initialRefreshPending =
        _controller.addAuthority == E2eAddAuthority.checking;
    WidgetsBinding.instance.addObserver(this);
    _listenRows();
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_visible) _controller.refreshProfiles();
    });
    // Keep route entry work outside Flutter's provider notification boundary.
    scheduleMicrotask(() {
      if (!mounted) return;
      _initialRefreshPending = false;
      if (_controller.addAuthority == E2eAddAuthority.checking) {
        unawaited(_controller.refresh());
      } else {
        unawaited(_controller.refreshAuthority());
        _controller.refreshAvailability?.call();
        _controller.refreshProfiles();
      }
    });
  }

  @override
  void didUpdateWidget(E2eDevicesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controllerProvider != widget.controllerProvider) {
      _controller = ref.read(widget.controllerProvider.notifier);
      _controllerScope = _controller.operationScope;
      _listenRows();
      scheduleMicrotask(() {
        if (mounted) unawaited(_controller.refresh());
      });
      _scheduleExpiry();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _rowsSubscription?.close();
    _refreshTimer?.cancel();
    _expiryTimer?.cancel();
    unawaited(_controller.closeOffer());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final state = ref.watch(widget.controllerProvider);
    if (!identical(_controllerScope, _controller.operationScope)) {
      _controllerScope = _controller.operationScope;
      scheduleMicrotask(() {
        if (mounted) unawaited(_controller.refresh());
      });
    }
    final c = _controller;
    // Preserve the old synchronous refresh projection on the first frame.
    final busy = state.busy || _initialRefreshPending;
    return SettingsScaffold(
      title: l.devices,
      actions: [
        IconButton(
          tooltip: l.retry,
          onPressed: busy ? null : c.refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
      child: ListView(
        padding: const EdgeInsets.all(AppSpacing.l),
        children: [
          if (busy) const LinearProgressIndicator(),
          if (state.addAuthority == E2eAddAuthority.ownerRequired)
            Text(l.e2eOwnerAuthorityRequired),
          if (state.offerCancelled) Text(l.agentProgressCancelled),
          if (state.canAdd && !state.cancelling)
            CtaButton(
              label: l.e2eAddDevice,
              shimmer: false,
              onPressed: busy ? null : widget.onAddCode,
            ),
          if (state.cancelling)
            CtaButton(
              label: l.cancel,
              variant: CtaVariant.secondary,
              onPressedAsync: busy ? null : c.closeOffer,
            ),
          if (state.unavailable ||
              state.result == E2eDeviceChange.unknown ||
              state.result == E2eDeviceChange.pending)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
              child: Text(l.e2ePairingUnknown),
            ),
          const SizedBox(height: AppSpacing.l),
          SettingsCard(
            children: [
              for (final d in state.devices)
                _deviceRow(context, d, state, c, l),
            ],
          ),
        ],
      ),
    );
  }

  String _addedDate(DateTime added, DateTime now, String locale) =>
      (added.year == now.year
              ? DateFormat.MMMd(locale)
              : DateFormat.yMMMd(locale))
          .format(added);

  static String _shortCode(String fingerprint) =>
      '${fingerprint.substring(0, 4).toUpperCase()} '
      '${fingerprint.substring(4, 8).toUpperCase()}';

  /// Removal cannot be undone, so it is sent only after the user confirms.
  Future<void> _confirmRevoke(
    BuildContext context,
    E2eDeviceRow d,
    String name,
    E2eDevicesState state,
    E2eDevicesController c,
    AppLocalizations l,
  ) async {
    // A shared name alone would not tell the user which device goes, so add
    // the short code when names repeat.
    final sameName = state.devices.any(
      (other) =>
          other.id != d.id &&
          (other.name ?? l.addCodeDeviceLabel(_shortCode(other.fingerprint))) ==
              name,
    );
    final confirmed = await showE2eRemoveDeviceConfirmation(
      context,
      device: sameName ? '$name · ${_shortCode(d.fingerprint)}' : name,
    );
    if (confirmed && context.mounted) await c.revoke(d.id);
  }

  Widget _deviceRow(
    BuildContext context,
    E2eDeviceRow d,
    E2eDevicesState state,
    E2eDevicesController c,
    AppLocalizations l,
  ) {
    final now = _now;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final dateLocale = locale == 'zh-Hant'
        ? 'zh_TW'
        : locale.replaceAll('-', '_');
    final shortCode = _shortCode(d.fingerprint);
    final name = d.name ?? l.addCodeDeviceLabel(shortCode);
    final online =
        !d.current &&
        d.presenceFresh &&
        d.lastSeenAt != null &&
        now.difference(d.lastSeenAt!).abs() <= const Duration(minutes: 2);
    final parts = <String>[
      if (!d.current && d.lastSeenAt != null)
        online
            ? l.devicesOnline
            : l.devicesLastOnline(
                formatRelativeConversationTime(
                  d.lastSeenAt!,
                  now,
                  locale: locale,
                ),
              ),
      if (d.platform case final platform?)
        switch (platform) {
          'android' => 'Android',
          'ios' => 'iOS',
          'macos' => 'macOS',
          'windows' => 'Windows',
          'linux' => 'Linux',
          _ => '',
        },
      if (d.addedAt case final added?)
        d.addedBy == null
            ? l.devicesAddedOn(_addedDate(added, now, dateLocale))
            : l.devicesAddedFromDevice(
                _addedDate(added, now, dateLocale),
                d.addedFromDevice ??
                    (d.addedFromFingerprint == null
                        ? l.unknown
                        : l.addCodeDeviceLabel(
                            '${d.addedFromFingerprint!.substring(0, 4).toUpperCase()} ${d.addedFromFingerprint!.substring(4, 8).toUpperCase()}',
                          )),
              ),
    ]..removeWhere((part) => part.isEmpty);
    return ListTile(
      key: ValueKey(d.id),
      leading: Icon(switch (d.platform) {
        'android' || 'ios' => AppIcons.smartphone,
        'macos' => AppIcons.desktopMac,
        'windows' || 'linux' => AppIcons.computer,
        _ => AppIcons.devices,
      }),
      title: d.current
          ? LayoutBuilder(
              builder: (context, constraints) => Wrap(
                spacing: AppSpacing.s,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: constraints.maxWidth),
                    child: Text(
                      name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  PillChip(label: l.thisDevice),
                ],
              ),
            )
          : Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: parts.isEmpty
          ? null
          : Text.rich(
              TextSpan(
                children: [
                  if (online)
                    TextSpan(
                      text: '● ',
                      style: AppTypography.note.copyWith(
                        color: context.chroma.success,
                      ),
                    ),
                  TextSpan(text: parts.join(' · ')),
                ],
              ),
              semanticsLabel: parts.join(' · '),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.note.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            shortCode,
            style: AppTypography.metaMono.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          if (!d.current && state.canRevoke)
            IconButton(
              tooltip: l.aiSharingRevoke,
              onPressed: state.busy
                  ? null
                  : () => _confirmRevoke(context, d, name, state, c, l),
              icon: const Icon(Icons.link_off),
            ),
        ],
      ),
    );
  }
}

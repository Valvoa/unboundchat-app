// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/app_icons.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../l10n/app_localizations.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../hermes/data/hermes_simple_mode_notice_store.dart';
import '../../hermes/presentation/widgets/hermes_simple_mode_sheet.dart';
import '../data/e2e_gateway_providers.dart';

/// Missing pins do not grant a plaintext mode: removed encrypted identities
/// retain a protected downgrade fence even after their route is deleted.
final hermesSimpleModeEligibleProvider = FutureProvider.autoDispose
    .family<bool, String>((ref, id) async {
      final access = ref.watch(localDataPartitionAccessProvider);
      if (access != LocalDataPartitionAccess.ready) return false;
      final store = ref.watch(hermesE2eGatewayStoreProvider);
      final pins = await ref.watch(hermesE2eGatewaysProvider.future);
      if (pins.containsKey(id) ||
          pins.values.any((route) => route['legacySource'] == id)) {
        return false;
      }
      try {
        await store.requireLegacy(id);
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'operation': LogValue.token('simple_mode_eligibility'),
            'state': LogValue.token('ok'),
            'eligible': LogValue.flag(true),
          },
        );
        return true;
      } on Object catch (error) {
        final retired =
            error is FormatException && error.message == 'downgrade_refused';
        AppLogger.instance.event(
          LogEvents.apiAgentProfileDegraded,
          fields: {
            'operation': LogValue.token('simple_mode_eligibility'),
            'reason': LogValue.token(
              retired ? 'downgrade_refused' : 'protected_state_unavailable',
            ),
            'eligible': LogValue.flag(false),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentSelectionUnavailable,
            ),
          },
        );
        return false;
      }
    });

/// Resolves a header disclosure only after local downgrade protection is known.
final hermesHeaderModeProvider = Provider.autoDispose
    .family<({String mode, String? reason}), String>((ref, id) {
      final pins = ref.watch(hermesE2eGatewaysProvider);
      if (pins.isLoading) return (mode: 'unknown', reason: 'pins_loading');
      if (pins.hasError) return (mode: 'unknown', reason: 'pins_error');
      final known = pins.asData?.value;
      if (known == null) return (mode: 'unknown', reason: 'pins_loading');
      if (known.containsKey(id)) return (mode: 'encrypted', reason: null);
      if (known.values.any((route) => route['legacySource'] == id)) {
        return (mode: 'legacy_history', reason: null);
      }
      final eligible = ref.watch(hermesSimpleModeEligibleProvider(id));
      return eligible.asData?.value == true
          ? (mode: 'simple', reason: null)
          : (mode: 'unknown', reason: 'eligibility_unavailable');
    });

/// Transport status comes only from loaded local pins, never a server claim.
class HermesTransportIndicator extends ConsumerStatefulWidget {
  const HermesTransportIndicator({
    this.gatewayId,
    this.showNoticeAutomatically = false,
    super.key,
  });

  final String? gatewayId;

  /// Only saved chats opt in; an unsaved new-agent composer never does.
  final bool showNoticeAutomatically;

  @override
  ConsumerState<HermesTransportIndicator> createState() =>
      _HermesTransportIndicatorState();
}

class _HermesTransportIndicatorState
    extends ConsumerState<HermesTransportIndicator> {
  Object? _scheduledOwner;
  Object? _loggedModeOwner;

  Future<void> _claimNotice(
    HermesSimpleModeNoticeStore store, {
    required bool Function() isCurrent,
    VoidCallback? onClaimed,
  }) async {
    try {
      await store.claimNotice(isCurrent: isCurrent, onClaimed: onClaimed);
    } on HermesSimpleModePreferenceFailure catch (error) {
      AppLogger.instance.event(
        LogEvents.uiHermesSimpleModePreferenceFailed,
        fields: {
          'action': LogValue.token(error.action),
          'errorCode': LogValue.errorCode(
            stableDiagnosticErrorCode(error.cause, 'ui'),
          ),
        },
        error: error.cause,
      );
    }
  }

  void _showNotice(String id) {
    unawaited(
      showHermesSimpleModeSheet(
        context,
        ref,
        gatewayId: id,
        onAction: (action) {
          AppLogger.instance.event(
            LogEvents.uiHermesSimpleModeNoticeObserved,
            fields: {
              'action': LogValue.token(action),
              'source': LogValue.token('auto'),
            },
          );
        },
      ),
    );
  }

  bool _isSimple(String id) {
    final pins = ref.read(hermesE2eGatewaysProvider);
    final known = pins.isLoading || pins.hasError ? null : pins.asData?.value;
    return known != null &&
        !known.containsKey(id) &&
        !known.values.any((route) => route['legacySource'] == id) &&
        ref.read(hermesSimpleModeEligibleProvider(id)).asData?.value == true;
  }

  void _scheduleNotice(String id, LocalDataIdentity identity) {
    final owner = (id, identity);
    if (_scheduledOwner == owner) return;
    _scheduledOwner = owner;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      bool current() =>
          mounted &&
          widget.showNoticeAutomatically &&
          widget.gatewayId == id &&
          ref.read(localDataIdentityProvider) == identity &&
          ref.read(localDataPartitionAccessProvider) ==
              LocalDataPartitionAccess.ready &&
          ModalRoute.of(context)?.isCurrent == true &&
          _isSimple(id);
      if (!current()) return;
      unawaited(
        _claimNotice(
          ref.read(hermesSimpleModeNoticeStoreProvider),
          isCurrent: current,
          onClaimed: () => _showNotice(id),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.gatewayId;
    if (id != null) {
      final mode = ref.watch(hermesHeaderModeProvider(id));
      final owner = (id, ref.watch(localDataIdentityProvider), mode);
      if (_loggedModeOwner != owner) {
        _loggedModeOwner = owner;
        AppLogger.instance.event(
          LogEvents.uiHermesHeaderModeObserved,
          fields: {
            'mode': LogValue.token(mode.mode),
            if (mode.reason != null) 'reason': LogValue.token(mode.reason!),
            if (mode.reason == 'pins_error') ...{
              'errorRuntimeType': LogValue.errorType(
                ref.read(hermesE2eGatewaysProvider).error!,
              ),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentSelectionUnavailable,
              ),
            },
          },
        );
      }
    }
    final pins = ref.watch(hermesE2eGatewaysProvider);
    final known = pins.isLoading || pins.hasError ? null : pins.asData?.value;
    final identity = ref.watch(localDataIdentityProvider);
    final access = ref.watch(localDataPartitionAccessProvider);
    final l = AppLocalizations.of(context)!;
    if (id == null || known == null) {
      _scheduledOwner = null;
      return const SizedBox.shrink();
    }
    final encrypted = known.containsKey(id);
    final history = known.values.any((route) => route['legacySource'] == id);
    if (!encrypted && !history) {
      final eligible = ref.watch(hermesSimpleModeEligibleProvider(id));
      if (eligible.asData?.value != true) {
        _scheduledOwner = null;
        return const SizedBox.shrink();
      }
      if (access != LocalDataPartitionAccess.ready) _scheduledOwner = null;
      if (widget.showNoticeAutomatically &&
          access == LocalDataPartitionAccess.ready) {
        _scheduleNotice(id, identity);
      }
      return const SizedBox.shrink();
    }
    _scheduledOwner = null;
    final label = encrypted ? l.e2eEncrypted : l.hermesE2eLegacyHistory;
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        child: Icon(
          encrypted ? AppIcons.lock : AppIcons.history,
          semanticLabel: label,
        ),
      ),
    );
  }
}

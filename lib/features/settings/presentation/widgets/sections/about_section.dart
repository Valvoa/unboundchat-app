// SPDX-License-Identifier: MIT
// ignore_for_file: use_build_context_synchronously

import '../../../../../core/errors/exceptions.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/paywall_copy.dart';
import '../../../../../core/config/app_config.dart';
import '../../../../../core/config/backend_build_profile.dart';
import '../../../../../core/constants/api_constants.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/crash_probe_config.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/store_config.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../services/settings/dev_mode_provider.dart';
import '../../../../../services/subscription/subscription_providers.dart';
import '../../../../../services/update/update_provider.dart';
import '../../../../../shared/providers/easter_eggs_provider.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../../../support/presentation/widgets/contact_developer_sheet.dart';
import '../../../../subscription/presentation/widgets/subscription_widgets.dart';
import '../../../data/providers/settings_service_providers.dart';
import '../../../data/providers/telemetry_choice_providers.dart'
    show telemetryChoiceOwnerProvider;
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/utils/legal_document_launcher.dart';
import '../../providers/app_version_provider.dart';
import '../settings_card.dart';
import '../settings_row.dart';
import '../settings_toggle_row.dart';
import '../update_dialog.dart';

/// Mobile-shell wrapper for the "About" section: contact-developer
/// sheet, version (with the 7-tap dev-mode easter egg), analytics
/// opt-out toggle, and platform-conditional auto-update check row.
class AboutSection extends StatelessWidget {
  const AboutSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.about),
        SettingsCard(children: aboutSectionTiles()),
      ],
    );
  }
}

/// Tile list for the About section. The "Check for updates" row is
/// gated by `Platform.isWindows || Platform.isAndroid` inside the
/// function so both shells share the conditional.
List<Widget> aboutSectionTiles() {
  return [
    const _ContactDeveloperTile(),
    const _LegalDocumentTile.terms(),
    const _LegalDocumentTile.privacy(),
    const _SourceCodeTile(),
    const _VersionTile(),
    const _DataCollectionTile(),
    if (!AppConfig.kIsFoss && (Platform.isWindows || Platform.isAndroid))
      const CheckForUpdatesTile(),
    if (CrashProbeConfig.isEnabled) ...[
      const _CrashProbeTile.coded(),
      const _CrashProbeTile.uncoded(),
    ],
  ];
}

class _CrashProbeTile extends StatelessWidget {
  const _CrashProbeTile.coded()
    : _isCoded = true,
      // Hardcoded English: verification-only probe UI is absent from store builds.
      _title = 'Crash probe: coded',
      _probeKind = 'coded';

  const _CrashProbeTile.uncoded()
    : _isCoded = false,
      // Hardcoded English: verification-only probe UI is absent from store builds.
      _title = 'Crash probe: uncoded',
      _probeKind = 'uncoded';

  final bool _isCoded;
  final String _title;
  final String _probeKind;

  @override
  Widget build(BuildContext context) {
    return SettingsRow(
      icon: _isCoded ? AppIcons.code : AppIcons.bugReportOutlined,
      title: _title,
      showChevron: false,
      onTap: () {
        AppLogger.instance.event(
          LogEvents.analyticsCrashProbeObserved,
          fields: {'probeKind': LogValue.token(_probeKind)},
        );
        if (_isCoded) {
          unawaited(
            Future.microtask(
              () => throw const CrashProbeCodedException(),
            ).catchError((Object error, StackTrace stackTrace) {
              Error.throwWithStackTrace(error, stackTrace);
            }),
          );
        } else {
          unawaited(
            Future.microtask(
              () => throw StateError('Crash probe: deliberate uncoded error'),
            ).catchError((Object error, StackTrace stackTrace) {
              Error.throwWithStackTrace(error, stackTrace);
            }),
          );
        }
      },
    );
  }
}

class _ContactDeveloperTile extends ConsumerWidget {
  const _ContactDeveloperTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.emailOutlined,
      title: l10n.contactDeveloper,
      subtitle: ApiConstants.supportEndpoint.isEmpty
          ? l10n.notConfigured
          : l10n.contactDeveloperSubtitle,
      showChevron: ApiConstants.supportEndpoint.isNotEmpty,
      onTap: ApiConstants.supportEndpoint.isEmpty
          ? null
          : () => showContactDeveloperSheet(context: context),
    );
  }
}

class _LegalDocumentTile extends StatelessWidget {
  const _LegalDocumentTile.terms() : document = LegalDocument.terms;

  const _LegalDocumentTile.privacy() : document = LegalDocument.privacy;

  final LegalDocument document;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (icon, title, url) = switch (document) {
      LegalDocument.terms => (
        AppIcons.descriptionOutlined,
        l10n.termsOfService,
        AppConfig.termsOfServiceUrl,
      ),
      LegalDocument.privacy => (
        AppIcons.shieldOutlined,
        l10n.privacyPolicy,
        AppConfig.privacyPolicyUrl,
      ),
    };

    return SettingsRow(
      icon: icon,
      title: title,
      subtitle: url.isEmpty ? l10n.notConfigured : url,
      semanticLabel: url.isEmpty ? '$title. ${l10n.notConfigured}' : title,
      showChevron: url.isNotEmpty,
      onTap: url.isEmpty ? null : () => openLegalDocument(context, document),
    );
  }
}

/// The permanent way to the code, for new people and after the news is closed.
class _SourceCodeTile extends StatelessWidget {
  const _SourceCodeTile();

  @override
  Widget build(BuildContext context) {
    final title = AppLocalizations.of(context)!.sourceCode;
    const page = ProjectPage.sourceCode;
    return SettingsRow(
      icon: AppIcons.code,
      title: title,
      subtitle: page.url,
      semanticLabel: title,
      onTap: () => openPublishedPage(context, page, page.url),
    );
  }
}

class _DataCollectionTile extends ConsumerStatefulWidget {
  const _DataCollectionTile();

  @override
  ConsumerState<_DataCollectionTile> createState() =>
      _DataCollectionTileState();
}

class _DataCollectionTileState extends ConsumerState<_DataCollectionTile> {
  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final isEnabled = ref.watch(analyticsEnabledProvider);
    final configured = BackendBuildProfile.selected.isConfigured;
    final l10n = AppLocalizations.of(context)!;

    return SettingsToggleRow(
      icon: AppIcons.insightsOutlined,
      title: l10n.helpImproveApp,
      subtitle: configured
          ? l10n.helpImproveAppDescription
          : l10n.notConfigured,
      value: isEnabled,
      onChanged: _saving
          ? null
          : (requested) async {
              if (_saving) return;
              // Without a backend there is nowhere to send reports, so every
              // tap saves a refusal, also over a yes that could not be read.
              final value = configured && requested;
              final analytics = ref.read(analyticsServiceProvider);
              final sentry = ref.read(sentryServiceProvider);
              final cue = ref.read(audioCueServiceProvider);
              // Deny both transports synchronously before cue or storage waits.
              // A failed save never reinstates withdrawn consent. The newest
              // choice here or in the first-run dialog owns the late notice.
              final owner = ref.read(telemetryChoiceOwnerProvider);
              final choice = owner.claim();
              final save = sentry.saveTelemetryChoice(value);
              if (!value) {
                ref.read(analyticsEnabledProvider.notifier).state = false;
              }
              // Observed at once. A slow SDK or report is no failed save.
              final effect = save.completion.then<(Object, StackTrace)?>(
                (_) => null,
                // log-hygiene: ignore reported below while this saved choice is current; the service logs every failure
                onError: (Object error, StackTrace stackTrace) =>
                    (error, stackTrace),
              );
              // Set by an acknowledgement within the deadline, even if Settings
              // closed meanwhile: leaving is no storage rejection.
              var acknowledged = false;
              await runGuardedAction<bool>(
                context,
                event: LogEvents.settingsAnalyticsPreferenceFailed,
                within: InteractionBudgets.storage,
                setBusy: (busy) => setState(() => _saving = busy),
                failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
                action: () async {
                  await save.acknowledged;
                  acknowledged = true;
                  return true;
                },
              );
              // A late acknowledgement follows the failure already reported.
              final saved = acknowledged;
              if (mounted) {
                ref.read(analyticsEnabledProvider.notifier).state =
                    analytics.isEnabled;
                await cue.playToggle();
              }
              final failure = await effect;
              // A replaced choice reports nothing; an unsaved one already did.
              if (!owner.isCurrent(choice)) return;
              final late = saved ? failure : null;
              if (late != null) {
                reportActionFailure(
                  event: LogEvents.settingsAnalyticsPreferenceFailed,
                  errorCode: AppErrorCode.boundedOperationFailed,
                  error: late.$1,
                  stackTrace: late.$2,
                );
              }
              if (!mounted) return;
              // The live state decides both the switch and the notice.
              final enabled = analytics.isEnabled;
              ref.read(analyticsEnabledProvider.notifier).state = enabled;
              if (late == null) return;
              owner.ownNotice(
                choice,
                AppFeedback.ownedError(
                  context,
                  value && enabled
                      ? l10n.helpImproveAppOnUnconfirmed
                      : !value && !enabled && !sentry.isEnabled
                      ? l10n.helpImproveAppOffIncomplete
                      : l10n.failedToSave(l10n.unknownError),
                ),
              );
            },
    );
  }
}

class CheckForUpdatesTile extends ConsumerStatefulWidget {
  const CheckForUpdatesTile({super.key});

  @override
  ConsumerState<CheckForUpdatesTile> createState() =>
      _CheckForUpdatesTileState();
}

class _CheckForUpdatesTileState extends ConsumerState<CheckForUpdatesTile> {
  bool _checking = false;
  Route<dynamic>? _checkingRoute;
  VoidCallback? _dismissStoreLaunchError;

  @override
  void dispose() {
    final dismissStoreLaunchError = _dismissStoreLaunchError;
    if (_checkingRoute != null || dismissStoreLaunchError != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _closeCheckingDialog();
        dismissStoreLaunchError?.call();
      });
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (AppConfig.kIsFoss) return const SizedBox.shrink();
    final updateState = ref.watch(updateNotifierProvider);
    final l10n = AppLocalizations.of(context)!;

    final isWindows = defaultTargetPlatform == TargetPlatform.windows;
    final isMicrosoftStore = isWindows && StoreConfig.isStoreVersion;
    if (isWindows) {
      ref.watch(autoUpdateCheckProvider);
    }

    String subtitle;
    if (updateState.isChecking) {
      subtitle = l10n.checking;
    } else if (updateState.hasUpdate) {
      final offer = updateState.updateInfo!;
      subtitle = offer.hasReleaseVersion
          ? l10n.updateAvailableTitle(offer.version)
          : l10n.updateAvailable;
    } else if (Platform.isAndroid &&
        !ref.read(updateNotifierProvider.notifier).isDirectAndroidBuild) {
      subtitle = l10n.checkForUpdatesPlayStoreSubtitle;
    } else if (isMicrosoftStore) {
      subtitle = l10n.checkForUpdatesStoreSubtitle;
    } else {
      subtitle = l10n.checkForUpdatesSubtitle;
    }

    Widget? trailing;
    if (updateState.isChecking) {
      trailing = const PixelHopIndicator();
    } else if (updateState.hasUpdate) {
      trailing = StatusPill(
        label: l10n.updateAvailableBadge,
        tone: StatusTone.amber,
      );
    }

    return SettingsRow(
      icon: updateState.hasUpdate ? AppIcons.systemUpdate : AppIcons.update,
      title: l10n.checkForUpdates,
      subtitle: subtitle,
      trailing: trailing,
      showChevron: trailing == null && !updateState.isChecking,
      onTap: _checking
          ? null
          : () => _handleTap(
              updateState,
              l10n,
              isMicrosoftStore: isMicrosoftStore,
            ),
    );
  }

  Future<void> _handleTap(
    UpdateState updateState,
    AppLocalizations l10n, {
    required bool isMicrosoftStore,
  }) async {
    if (_checking) return;
    if (updateState.hasUpdate) {
      showUpdateDialog(context, ref);
      return;
    }

    setState(() => _checking = true);
    try {
      if (isMicrosoftStore) {
        _dismissStoreLaunchError?.call();
        _dismissStoreLaunchError = null;
        final result = await ref
            .read(updateNotifierProvider.notifier)
            .openStorePage();
        if (mounted && result == UpdatePageLaunchResult.failed) {
          _dismissStoreLaunchError = AppFeedback.ownedError(
            context,
            l10n.updateFailed(l10n.unknownError),
          );
        }
        return;
      }

      unawaited(
        showUpdateCheckingDialog(
          context,
          onRouteCreated: (route) => _checkingRoute = route,
        ),
      );
      await ref
          .read(updateNotifierProvider.notifier)
          .checkForUpdates(force: true);
    } finally {
      _closeCheckingDialog();
      if (mounted) {
        setState(() => _checking = false);
      }
    }
    if (!mounted) return;
    final newState = ref.read(updateNotifierProvider);
    if (newState.hasUpdate) {
      showUpdateDialog(context, ref);
    } else if (newState.error == null) {
      AppFeedback.info(context, l10n.upToDate);
    } else {
      AppFeedback.error(context, l10n.updateFailed(l10n.unknownError));
    }
  }

  void _closeCheckingDialog() {
    final route = _checkingRoute;
    _checkingRoute = null;
    if (route == null || !route.isActive) return;

    if (route.isCurrent) {
      route.navigator?.pop();
    } else {
      route.navigator?.removeRoute(route);
    }
  }
}

/// Version row with the existing 7-tap easter egg for dev mode and, in debug
/// builds only, the follow-up debug-Pro flow once dev mode is on.
class _VersionTile extends ConsumerStatefulWidget {
  const _VersionTile();

  @override
  ConsumerState<_VersionTile> createState() => _VersionTileState();
}

class _VersionTileState extends ConsumerState<_VersionTile> {
  int _devTapCount = 0;
  DateTime? _lastTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final versionAsync = ref.watch(appVersionProvider);
    final isDebugBuild = ref.watch(isDebugBuildProvider);
    final isDevMode = ref.watch(devModeProvider);

    String subtitle = versionAsync.when(
      data: (version) => version,
      loading: () => '...',
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('about_section'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return l10n.unknown;
      },
    );

    // The debug-Pro suffix is debug-only, but the word "Pro" must not appear
    // at all on a build that sells no subscription.
    if (isDebugBuild && PaywallCopy.showPaidFeatureReminders) {
      final debugProAsync = ref.watch(debugProActiveProvider);
      final isDebugProActive =
          debugProAsync.whenOrNull(data: (active) => active) ?? false;
      if (isDebugProActive) {
        final exp = ref
            .watch(debugProExpirationProvider)
            .whenOrNull(data: (date) => date);
        if (exp != null) {
          final daysLeft = exp.difference(DateTime.now()).inDays;
          subtitle += ' (Pro: ${daysLeft}d left)';
        }
      }
    }
    if (isDevMode) {
      subtitle += ' (Dev)';
    }

    return SettingsRow(
      icon: AppIcons.infoOutline,
      title: l10n.version,
      subtitle: subtitle,
      showChevron: false,
      onTap: () => _handleTap(context),
    );
  }

  Future<void> _handleTap(BuildContext context) async {
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final l10n = AppLocalizations.of(context)!;

    final isDevMode = ref.read(devModeProvider);
    if (!isDevMode) {
      final now = DateTime.now();
      if (_lastTap != null && now.difference(_lastTap!).inSeconds > 3) {
        _devTapCount = 0;
      }
      _lastTap = now;
      _devTapCount++;

      final remaining = 7 - _devTapCount;
      if (remaining <= 0) {
        _devTapCount = 0;
        await ref.read(devModeProvider.notifier).setEnabled(true);
        if (mounted) {
          AppFeedback.success(context, l10n.devModeEnabled);
          ref.read(easterEggsProvider.notifier).trigger(EggId.version, context);
        }
        return;
      } else if (remaining <= 3) {
        scaffoldMessenger.hideCurrentSnackBar();
        scaffoldMessenger.showSnackBar(
          SnackBar(
            content: Text(l10n.devModeTapsRemaining(remaining)),
            duration: const Duration(milliseconds: 800),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
    } else {
      // Dev Mode exposes diagnostics in release builds, but it must never
      // become a local purchase/entitlement bypass.
      if (!ref.read(isDebugBuildProvider)) return;
      if (!PaywallCopy.showPaidFeatureReminders) return;

      final service = ref.read(debugProServiceProvider);
      final result = await service.handleVersionTap();
      if (!mounted) return;

      switch (result) {
        case ProGrantedResult():
          ref.invalidate(debugProActiveProvider);
          ref.invalidate(debugProExpirationProvider);
          AppFeedback.success(context, l10n.debugProEnabled);
        case TapsRemainingResult(remaining: final remaining):
          if (remaining <= 3) {
            scaffoldMessenger.hideCurrentSnackBar();
            scaffoldMessenger.showSnackBar(
              SnackBar(
                content: Text(l10n.debugProTapsRemaining(remaining)),
                duration: const Duration(milliseconds: 800),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        case AlreadyActiveResult():
          AppFeedback.info(context, l10n.devModeAlreadyActive);
      }
    }
  }
}

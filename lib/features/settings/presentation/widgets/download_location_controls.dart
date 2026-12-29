// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../data/providers/download_location_provider.dart';
import 'settings_row.dart';
import 'settings_toggle_row.dart';

bool get _canChooseFolder =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux ||
    defaultTargetPlatform == TargetPlatform.android;

/// Presents destination failures without retrying the save. Unknown outcomes
/// retain unconfirmed-save feedback and allow changing future destinations.
bool showDownloadLocationError(
  BuildContext context,
  WidgetRef ref,
  Object error,
) {
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS ||
      error is! LoggableError ||
      (error.errorCode != AppErrorCode.downloadLocationUnavailable &&
          error.errorCode != AppErrorCode.fileSaveDestinationOutcomeUnknown)) {
    return false;
  }
  final l10n = AppLocalizations.of(context)!;
  // The destination boundary owns the failure event; this notice never retries
  // a save. Choosing a folder affects the next explicit user save only.
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return false;
  messenger.clearSnackBars();
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        error.errorCode == AppErrorCode.fileSaveDestinationOutcomeUnknown
            ? l10n.fileSaveUnconfirmed
            : l10n.downloadLocationUnavailable,
      ),
      action: _canChooseFolder
          ? SnackBarAction(
              label: l10n.downloadChooseFolder,
              onPressed: () => _changeLocation(
                context,
                ref,
                () =>
                    ref.read(downloadLocationProvider.notifier).chooseFolder(),
              ),
            )
          : null,
    ),
  );
  return true;
}

Future<void> _changeLocation(
  BuildContext context,
  WidgetRef ref,
  Future<void> Function() action,
) async {
  if (!context.mounted) return;
  try {
    await action();
  } catch (error) {
    // DownloadLocationNotifier reports picker and persistence failures.
    if (context.mounted) {
      AppFeedback.error(
        context,
        AppLocalizations.of(
          context,
        )!.failedToSave(AppLocalizations.of(context)!.unknownError),
      );
    }
  }
}

/// Destination rows, placed directly after Backup & restore in the Data card.
class DownloadLocationControls extends ConsumerWidget {
  const DownloadLocationControls({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final choice = ref.watch(downloadLocationProvider);
    final path = ref.watch(downloadDefaultPathProvider);
    final saved = choice.asData?.value;
    final enabled = saved != null;
    String unavailable(Object error) {
      AppLogger.instance.event(
        LogEvents.uiSectionUnavailable,
        fields: {
          'entityKind': LogValue.token('download_location'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.downloadPreferenceFailed,
          ),
        },
      );
      return l10n.couldNotLoadThisSection;
    }

    final subtitle = choice.when(
      loading: () => l10n.loading,
      error: (error, _) => unavailable(error),
      data: (value) =>
          value.customPath ??
          value.androidTreeUri ??
          (defaultTargetPlatform == TargetPlatform.android
              ? l10n.downloadAskEveryTimeDescription
              : path.when(
                  data: (value) => value,
                  loading: () => l10n.loading,
                  error: (error, _) => unavailable(error),
                )),
    );
    final rows = <Widget>[
      SettingsRow(
        icon: AppIcons.folder,
        title: l10n.downloadLocationTitle,
        subtitle: subtitle,
        middleEllipsisSubtitle: true,
        semanticLabel: '${l10n.downloadLocationTitle}, $subtitle',
        enabled: enabled && !saved.askEveryTime,
        onTap: enabled && !saved.askEveryTime && _canChooseFolder
            ? () => _changeLocation(
                context,
                ref,
                () =>
                    ref.read(downloadLocationProvider.notifier).chooseFolder(),
              )
            : null,
      ),
      if (saved?.customPath != null || saved?.androidTreeUri != null)
        SettingsRow(
          icon: AppIcons.restore,
          title: l10n.resetToDefault,
          onTap: () => _changeLocation(
            context,
            ref,
            () => ref.read(downloadLocationProvider.notifier).resetFolder(),
          ),
        ),
      SettingsToggleRow(
        icon: AppIcons.folderOpen,
        title: l10n.downloadAskEveryTime,
        subtitle: l10n.downloadAskEveryTimeDescription,
        value: saved?.askEveryTime ?? false,
        onChanged: enabled
            ? (value) => _changeLocation(
                context,
                ref,
                () => ref
                    .read(downloadLocationProvider.notifier)
                    .setAskEveryTime(value),
              )
            : null,
      ),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < rows.length; index++) ...[
          if (index > 0)
            ColoredBox(
              color: context.chroma.borderSubtle,
              child: const SizedBox(height: 1, width: double.infinity),
            ),
          rows[index],
        ],
      ],
    );
  }
}

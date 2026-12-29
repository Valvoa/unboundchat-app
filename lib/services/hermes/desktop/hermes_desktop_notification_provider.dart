// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/config/locale_provider.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/navigation/app_router.dart';
import '../../../core/navigation/notification_route_admission.dart';
import '../../../features/hermes/hermes_messenger_provider.dart';
import '../../../l10n/app_localizations.dart';
import '../../app_lifecycle_service.dart';
import '../../background/background_streaming_service.dart';
import '../../notifications/notification_content_settings.dart';
import '../../security/app_lock_service.dart';
import '../../system_tray/system_tray_service.dart';
import '../../window/window_state_service.dart';
import 'hermes_desktop_notifications.dart';
import 'hermes_desktop_reply_source.dart';
import 'hermes_desktop_text.dart';

/// Starts only at the shell's existing notification initialization site.
final hermesDesktopNotificationServiceProvider =
    Provider<HermesDesktopNotifications?>((ref) {
      if (!(Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
        return null;
      }
      final identity = ref.watch(localDataIdentityProvider);
      final access = ref.watch(localDataPartitionAccessProvider);
      final partition = ref.watch(localDataPartitionControllerProvider);
      if (access != LocalDataPartitionAccess.ready ||
          !partition.isReady ||
          partition.activeIdentity != identity) {
        return null;
      }
      final repository = ref.watch(hermesMessengerRepositoryProvider);
      if (repository is! HermesConversationBindingLookup) return null;
      var live = true;
      final plugin = FlutterLocalNotificationsPlugin();
      final lifecycle = ref.read(appLifecycleServiceProvider);
      final router = ref.read(appRouterProvider);
      final previousOwner = _notificationRetirement;
      final service = HermesDesktopNotifications(
        readJournal: () async {
          await previousOwner;
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          return (prefs.getStringList(_journalKey) ?? [])
              .map(int.parse)
              .toSet();
        },
        writeJournal: (chats) async {
          final prefs = await SharedPreferences.getInstance();
          if (!await prefs.setStringList(
            _journalKey,
            chats.map((chat) => chat.toString()).toList(),
          )) {
            throw StateError('Hermes notification journal unavailable');
          }
        },
        replies: watchHermesDesktopReplies(ref.watch(databaseProvider)),
        readReply: (reply) => readHermesDesktopReply(
          repository as HermesConversationBindingLookup,
          reply,
        ),
        show: (alert) => plugin.show(
          id: alert.id,
          title: alert.title,
          body: alert.body,
          payload: alert.payload,
          notificationDetails: const NotificationDetails(
            linux: LinuxNotificationDetails(),
            windows: WindowsNotificationDetails(),
            macOS: DarwinNotificationDetails(),
          ),
        ),
        cancel: (id) => plugin.cancel(id: id),
        visibility: () async {
          final choice = await ref
              .read(notificationContentVisibilityProvider.notifier)
              .current();
          if (!live || !ref.mounted) {
            return NotificationContentVisibility.anonymous;
          }
          final lock = ref.read(appLockServiceProvider);
          return !lock.isResolved || lock.isLocked
              ? NotificationContentVisibility.anonymous
              : choice;
        },
        strings: () => hermesDesktopStrings(
          lookupAppLocalizations(
            ref.read(localeProvider) ??
                AppLocales.resolvePreferredLocales(
                  WidgetsBinding.instance.platformDispatcher.locales,
                  AppLocalizations.supportedLocales,
                ),
          ),
        ),
        isFocused: () => WindowStateService.isFocused,
        openChat: () => lifecycle.currentOpenConversationId,
        isCurrent: () =>
            live &&
            ref.mounted &&
            ref.read(localDataIdentityProvider) == identity &&
            ref.read(localDataPartitionAccessProvider) ==
                LocalDataPartitionAccess.ready,
        restoreWindow: () async {
          await ref.read(systemTrayServiceProvider).showWindow();
          if (await windowManager.isMinimized()) await windowManager.restore();
          await windowManager.focus();
        },
        tapPayloads: BackgroundStreamingService.notificationTapPayloads,
        // The shared tap owner has already accepted this payload. Join its
        // committed route before exposing the window, without replaying the tap.
        routeTap: (_) => ref.read(notificationRouteAdmissionProvider).settled,
      );
      void onRoute() {
        final path = router.routeInformationProvider.value.uri.pathSegments;
        if (path.length == 2 && path.first == 'chat') {
          final chat = int.tryParse(path[1]);
          if (chat != null && chat > 0) service.chatOpened(chat);
        }
      }

      router.routeInformationProvider.addListener(onRoute);
      final focus = _HermesDesktopFocusListener(() {
        final chat = lifecycle.currentOpenConversationId;
        if (chat != null) service.chatOpened(chat);
      });
      windowManager.addListener(focus);
      ref.listen(notificationContentVisibilityProvider, (_, _) {
        service.privacyChanged();
      });
      ref.listen(appLockServiceProvider, (_, _) => service.privacyChanged());
      ref.onDispose(() {
        live = false;
        router.routeInformationProvider.removeListener(onRoute);
        windowManager.removeListener(focus);
        // A new partition must not publish before this owner's journal cleanup.
        _notificationRetirement = service.dispose();
        unawaited(_notificationRetirement);
      });
      return service;
    });

final class _HermesDesktopFocusListener extends WindowListener {
  _HermesDesktopFocusListener(this.opened);
  final void Function() opened;

  @override
  void onWindowFocus() => opened();
}

// Device-wide: a partition change must also retract the previous owner's slots.
const _journalKey = 'hermes_desktop_notification_slots_v1';

Future<void> _notificationRetirement = Future.value();

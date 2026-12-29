// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter/services.dart';

import '../../core/config/locale_provider.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../../l10n/app_localizations.dart';

/// Android document capabilities stay opaque; no URI is converted into a path.
/// The preference/save boundaries own diagnostics for channel errors.
class AndroidDownloadTree {
  const AndroidDownloadTree({
    this.channel = const MethodChannel('com.marko.unboundchat/download_tree'),
  });

  final MethodChannel channel;

  Future<String?> choose() =>
      NativeDialogScope.run(() => channel.invokeMethod<String>('choose'));

  Future<String> write(String tree, String name, Uint8List bytes) async {
    final receipt = await channel.invokeMethod<String>('write', {
      'tree': tree,
      'name': name,
      'bytes': bytes,
    });
    if (receipt == null) throw StateError('Missing download receipt');
    return receipt;
  }

  Future<void> showUnavailableNotice(String message) =>
      channel.invokeMethod<void>('notice', {'message': message});

  static String defaultUnavailableNotice() {
    final locale = AppLocales.resolvePreferredLocales(
      PlatformDispatcher.instance.locales,
      AppLocalizations.supportedLocales,
    );
    return lookupAppLocalizations(locale).downloadLocationUnavailable;
  }
}

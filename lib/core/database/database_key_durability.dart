// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';

/// Commits the plugin's data and wrapped-key preferences before SQLCipher opens.
final class DatabaseKeyDurability {
  DatabaseKeyDurability({
    MethodChannel channel = const MethodChannel(
      'com.marko.unboundchat/database_key_durability',
    ),
    bool? isAndroid,
  }) : _channel = channel,
       isRequired = isAndroid ?? Platform.isAndroid;

  final MethodChannel _channel;
  final bool isRequired;

  Future<bool> flush() async =>
      !isRequired || await _channel.invokeMethod<bool>('flush') == true;
}

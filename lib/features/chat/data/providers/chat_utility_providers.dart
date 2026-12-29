// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/clipboard/rich_clipboard_service.dart';
import '../../../../services/clipboard/windows_clipboard_service.dart';
import '../../../../services/file/image_saver_service.dart';

final chatClipboardControllerProvider = Provider<ChatClipboardController>(
  ChatClipboardController.new,
);

final chatFileSaveControllerProvider = Provider<ChatFileSaveController>(
  ChatFileSaveController.new,
);

/// Session-only committed queries for the current local-data partition.
final recentSearchQueriesProvider =
    NotifierProvider<RecentSearchQueriesNotifier, List<String>>(
      RecentSearchQueriesNotifier.new,
    );

/// Retires query content when identity or partition readiness changes.
class RecentSearchQueriesNotifier extends Notifier<List<String>> {
  @override
  List<String> build() {
    ref.watch(localDataIdentityProvider);
    ref.watch(localDataPartitionAccessProvider);
    return const [];
  }

  /// Remembers at most five distinct queries explicitly committed by the user.
  void remember(String query) {
    if (ref.read(localDataPartitionAccessProvider) !=
        LocalDataPartitionAccess.ready) {
      return;
    }
    final value = query.trim();
    if (value.isEmpty) return;
    state = List.unmodifiable([
      value,
      ...state.where((item) => item != value).take(4),
    ]);
  }
}

class ChatClipboardController {
  ChatClipboardController(this._ref);

  final Ref _ref;

  RichClipboardService get _richClipboard =>
      _ref.read(richClipboardServiceProvider);

  Future<bool> copyAsRichText(String markdownContent) {
    return _richClipboard.copyAsRichText(markdownContent);
  }

  Future<void> copyPlainText(String text) {
    return _richClipboard.copyPlainText(text);
  }

  List<String> getWindowsFilePathsFromClipboard() {
    return WindowsClipboardService.getFilePathsFromClipboard();
  }

  /// Whether the clipboard holds non-empty plain text.
  Future<bool> hasPlainText() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text?.isNotEmpty ?? false;
  }
}

class ChatFileSaveController {
  ChatFileSaveController(this._ref);

  final Ref _ref;

  FileSaverService get _fileSaver => _ref.read(fileSaverServiceProvider);

  Future<String> saveFile(String sourcePath, {String? customName}) {
    return _fileSaver.saveFile(sourcePath, customName: customName);
  }

  Future<String> saveImage(String sourcePath, {String? customName}) {
    return _fileSaver.saveImage(sourcePath, customName: customName);
  }

  Future<String> saveImageBytes(Uint8List bytes, {required String fileName}) {
    return _fileSaver.saveImageBytes(bytes, fileName: fileName);
  }
}

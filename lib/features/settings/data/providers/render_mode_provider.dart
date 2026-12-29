// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/platform/render_mode_channel.dart';

export '../../../../services/platform/render_mode_channel.dart'
    show AndroidRenderMode;

final renderModeChannelProvider = Provider((ref) => RenderModeChannel());

/// Saving never changes a live view; errors leave a visible reload action.
class RenderModeNotifier extends AsyncNotifier<AndroidRenderMode> {
  @override
  Future<AndroidRenderMode> build() =>
      ref.watch(renderModeChannelProvider).read();

  Future<void> setMode(AndroidRenderMode mode) async {
    if (state.isLoading || !state.hasValue || state.value == mode) return;
    state = const AsyncLoading();
    state = await AsyncValue.guard(() async {
      await ref.read(renderModeChannelProvider).write(mode);
      return ref.read(renderModeChannelProvider).read();
    });
  }
}

final renderModeProvider =
    AsyncNotifierProvider<RenderModeNotifier, AndroidRenderMode>(
      RenderModeNotifier.new,
      retry: (_, _) => null,
    );

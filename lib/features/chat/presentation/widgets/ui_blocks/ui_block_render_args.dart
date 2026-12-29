// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import '../../../domain/ui_blocks/ui_block_base.dart';

/// Shared inputs for native widgets, independent of message transport.
class UiBlockRenderArgs {
  const UiBlockRenderArgs({
    required this.block,
    this.onSend,
    this.initialState = const {},
    this.onChanged,
    this.enabled = true,
  });
  final UiBlock block;
  final Future<bool> Function(String)? onSend;
  final Map<String, dynamic> initialState;
  final ValueChanged<Map<String, dynamic>?>? onChanged;
  final bool enabled;
}

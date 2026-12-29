// SPDX-License-Identifier: MIT
import 'ui_block_base.dart';
import 'types/table/table.dart';

/// Preserves rejected source for the renderer's visible fallback.
final class UiBlockInvalid extends UiBlock {
  const UiBlockInvalid({
    required this.reason,
    required this.source,
    this.tablePreview,
    super.title,
  });
  final UiBlockInvalidReason reason;
  final String source;
  final UiTableBlock? tablePreview;
}

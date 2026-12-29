// SPDX-License-Identifier: MIT
import 'types/table/table_limits.dart';

/// Common wire limit and stable aliases for existing table callers.
abstract final class UiBlockLimits {
  static const maxSourceBytes = 512 * 1024;
  static const maxTableRows = UiTableLimits.maxRows;
  static const maxTableColumns = UiTableLimits.maxColumns;
  static const maxTableCellRunes = UiTableLimits.maxCellRunes;
  static const previewRows = UiTableLimits.previewRows;
}

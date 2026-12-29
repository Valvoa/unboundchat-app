// SPDX-License-Identifier: MIT
// Incomplete numeric edits survive separately from bounded numeric values.
bool uiStateNumber(Object? value, double? min, double? max) =>
    value is num &&
    value.isFinite &&
    (min == null || value >= min) &&
    (max == null || value <= max);
bool uiStateRawNumber(Object? value, double? min, double? max) =>
    value is String &&
    (double.tryParse(value) == null ||
        uiStateNumber(double.tryParse(value), min, max));

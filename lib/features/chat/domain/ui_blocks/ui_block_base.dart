// SPDX-License-Identifier: MIT
/// A validated visual payload, or a visible raw-source fallback.
abstract class UiBlock {
  const UiBlock({this.title});
  final String? title;
}

/// Stable reasons for displaying the original JSON instead of a visual.
enum UiBlockInvalidReason {
  tooLarge,
  malformedJson,
  notAnObject,
  unsupportedVersion,
  unknownType,
  missingField,
  wrongType,
  outOfRange,
  tooMany,
}

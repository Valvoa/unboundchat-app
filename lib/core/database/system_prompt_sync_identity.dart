// SPDX-License-Identifier: MIT
import 'package:uuid/uuid.dart';

/// Frozen forever: changing this re-identifies every built-in persona on every
/// device, so independently seeded personas would no longer converge.
const String kSystemPromptSyncNamespace =
    '9a8c44e3-9acf-4fd4-a7c0-579b2cab782f';

/// Gives independently seeded copies of a built-in persona the same identity.
String builtInSystemPromptSyncId(String builtInKey) => const Uuid().v5(
  kSystemPromptSyncNamespace,
  'system_prompt:builtin:$builtInKey',
);

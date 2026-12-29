// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Keeps a stable call identity with room for native and RPC suffixes.
/// The tool result column permits at most 200 characters.
String boundedSessionToolCallId(String id) =>
    RegExp(r'^[A-Za-z0-9_-]{1,96}$').hasMatch(id)
    ? id
    : 'call_${sha256.convert(utf8.encode(id))}';

/// Keeps unknown provider names within the tool result column limit.
String boundedSessionToolName(String name) =>
    RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(name)
    ? name
    : 'invalid_tool_${sha256.convert(utf8.encode(name)).toString().substring(0, 48)}';

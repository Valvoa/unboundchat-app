// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

/// Shared chat clock, honoring the device's explicit 24-hour preference.
String formatChatMessageTime(BuildContext context, DateTime time) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(time),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

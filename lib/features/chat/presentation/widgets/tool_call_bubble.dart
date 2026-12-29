// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '_pulse_halo.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Inline card listing the tool calls executed during an assistant's
/// response. Steps are rendered top-to-bottom with a numbered circle:
/// success for completed steps, accent with a pulse halo for the running step
/// (derived from [messageStatus]).
class ToolCallBubble extends StatelessWidget {
  final String toolCallsJson;
  final MessageStatus? messageStatus;

  const ToolCallBubble({
    super.key,
    required this.toolCallsJson,
    this.messageStatus,
  });

  List<String> get _toolNames {
    try {
      final decoded = jsonDecode(toolCallsJson) as List;
      // Consume and validate every field used by rendering within this guard.
      // Lazy casts defer shape errors until widget construction, past the catch.
      return decoded.map((entry) {
        if (entry is! Map<String, dynamic>) {
          throw const FormatException('invalid_tool_call_entry');
        }
        final function = entry['function'];
        if (function != null && function is! Map<String, dynamic>) {
          throw const FormatException('invalid_tool_call_function');
        }
        final name = (function as Map<String, dynamic>?)?['name'];
        if (name != null && name is! String) {
          throw const FormatException('invalid_tool_call_name');
        }
        return name as String? ?? 'tool';
      }).toList();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatToolCallsDecodeDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
        },
        error: error,
        stackTrace: stackTrace,
      );
      // Malformed tool-call JSON — render nothing rather than crash.
      return [];
    }
  }

  @override
  Widget build(BuildContext context) {
    final calls = _toolNames;
    if (calls.isEmpty) return const SizedBox.shrink();

    final isStreaming = messageStatus == MessageStatus.streaming;
    final lastIndex = calls.length - 1;

    return Container(
      margin: const EdgeInsets.symmetric(vertical: AppSpacing.m),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < calls.length; i++) ...[
            if (i > 0) const SizedBox(height: 6),
            _ToolStepRow(
              stepNumber: i + 1,
              toolName: calls[i],
              isRunning: isStreaming && i == lastIndex,
              labelForTool: _legacyToolStatusLabel,
            ),
          ],
        ],
      ),
    );
  }
}

// Historical tool calls still need their original labels in old chat rows.
String _legacyToolStatusLabel(String toolName) => switch (toolName) {
  'memory_store' => 'Saved record',
  'memory_query' => 'Queried data',
  'memory_update' => 'Updated record',
  'memory_delete' => 'Deleted record',
  'memory_aggregate' => 'Calculated stats',
  'task_create' => 'Created task',
  'task_list' => 'Listed tasks',
  'task_update' => 'Updated task',
  'task_complete' => 'Completed task',
  'task_delete' => 'Deleted task',
  _ => 'Tool executed',
};

class _ToolStepRow extends StatelessWidget {
  final int stepNumber;
  final String toolName;
  final bool isRunning;
  final String Function(String toolName) labelForTool;

  const _ToolStepRow({
    required this.stepNumber,
    required this.toolName,
    required this.isRunning,
    required this.labelForTool,
  });

  IconData _iconFor(String name) => switch (name) {
    'memory_store' => AppIcons.saveOutlined,
    'memory_query' => AppIcons.search,
    'memory_update' => AppIcons.editOutlined,
    'memory_delete' => AppIcons.deleteOutline,
    'memory_aggregate' => AppIcons.calculateOutlined,
    _ => AppIcons.buildOutlined,
  };

  @override
  Widget build(BuildContext context) {
    final stepBg = isRunning
        ? context.chroma.accentContainer
        : context.chroma.successContainer;
    final stepFg = isRunning ? context.chroma.accent : context.chroma.success;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 26,
          height: 26,
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (isRunning)
                PulseHalo(active: true, color: context.chroma.accent, size: 18),
              Container(
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  color: stepBg,
                  shape: BoxShape.circle,
                ),
                alignment: Alignment.center,
                child: Text(
                  '$stepNumber',
                  style: AppTypography.mono.copyWith(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    color: stepFg,
                    letterSpacing: 0,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        Icon(_iconFor(toolName), size: 14, color: context.chroma.textTertiary),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            labelForTool(toolName),
            style: TextStyle(fontSize: 13, color: context.chroma.textSecondary),
          ),
        ),
      ],
    );
  }
}

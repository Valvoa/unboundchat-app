// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/linear_markdown_components.dart';

/// Keeps the existing math renderer and wraps only display equations.
List<MarkdownComponent> answerMathComponents(
  List<MarkdownComponent> components,
) => [
  for (final component in components)
    component is LatexMathMultiLine ? _ScrollableMathMd() : component,
];

class _ScrollableMathMd extends TableBoundedDisplayMathMd {
  @override
  Widget build(BuildContext context, String text, GptMarkdownConfig config) =>
      _ScrollableAnswerMath(child: super.build(context, text, config));
}

class _ScrollableAnswerMath extends StatefulWidget {
  const _ScrollableAnswerMath({required this.child});
  final Widget child;

  @override
  State<_ScrollableAnswerMath> createState() => _ScrollableAnswerMathState();
}

class _ScrollableAnswerMathState extends State<_ScrollableAnswerMath> {
  final _controller = ScrollController();
  double? _loggedExtent;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_controller.hasClients) return;
      final extent = _controller.position.maxScrollExtent;
      if (extent <= 0 || extent == _loggedExtent) return;
      _loggedExtent = extent;
      AppLogger.instance.event(
        LogEvents.chatMathLayoutDegraded,
        fields: {
          'phase': LogValue.token('horizontal_scroll'),
          'overflowPixels': LogValue.count(extent.ceil()),
          'reachable': LogValue.flag(true),
          'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
          'errorRuntimeType': LogValue.errorType(StateError('wide_math')),
        },
      );
    });
    return SingleChildScrollView(
      controller: _controller,
      scrollDirection: Axis.horizontal,
      child: widget.child,
    );
  }
}

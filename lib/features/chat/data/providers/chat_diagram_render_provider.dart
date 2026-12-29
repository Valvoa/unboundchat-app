// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/diagram/diagram_render_service.dart';
import '../../../../services/diagram/mermaid_svg_processor.dart';
import '../../../../services/logging/log_fields.dart';

final chatDiagramRenderControllerProvider =
    Provider<ChatDiagramRenderController>(ChatDiagramRenderController.new);

class ChatDiagramRenderController {
  ChatDiagramRenderController(this._ref);

  final Ref _ref;

  DiagramRenderService get _diagramRenderer =>
      _ref.read(diagramRenderServiceProvider);

  bool hasConsent(String code) => _diagramRenderer.hasConsent(code);

  void grantConsent(String code) => _diagramRenderer.grantConsent(code);

  /// Cache-only presentation lookup. A miss never invokes remote rendering.
  Future<String?> cachedMermaid(
    String code, {
    required bool isDark,
    required ChatDiagramColors colors,
  }) async {
    final rawSvg = await _diagramRenderer.getCachedMermaidSvg(
      code,
      isDark: isDark,
    );
    return rawSvg == null ? null : processSvg(rawSvg, colors: colors);
  }

  Future<String> renderMermaid(
    String code, {
    required bool isDark,
    required ChatDiagramColors colors,
  }) async {
    try {
      final rawSvg = await _diagramRenderer.fetchMermaidSvg(
        code,
        isDark: isDark,
      );
      return processSvg(rawSvg, colors: colors);
    } on DiagramRenderException catch (e) {
      throw ChatDiagramRenderException(e.message, type: e.type);
    }
  }

  String processSvg(String rawSvg, {required ChatDiagramColors colors}) {
    try {
      return MermaidSvgProcessor.process(
        rawSvg,
        nodeFill: colors.nodeFill,
        nodeStroke: colors.nodeStroke,
        textColor: colors.textColor,
        edgeColor: colors.edgeColor,
        bgColor: colors.bgColor,
      );
    } on DiagramRenderException catch (e) {
      throw ChatDiagramRenderException(e.message, type: e.type);
    }
  }
}

class ChatDiagramColors {
  const ChatDiagramColors({
    required this.nodeFill,
    required this.nodeStroke,
    required this.textColor,
    required this.edgeColor,
    required this.bgColor,
  });

  final Color nodeFill;
  final Color nodeStroke;
  final Color textColor;
  final Color edgeColor;
  final Color bgColor;
}

class ChatDiagramRenderException with LoggableError implements Exception {
  const ChatDiagramRenderException(this.message, {required this.type});

  final String message;
  final DiagramRenderFailureType type;

  @override
  String get errorCode => switch (type) {
    DiagramRenderFailureType.invalidSyntax =>
      AppErrorCode.chatDiagramInvalidSyntax,
    DiagramRenderFailureType.invalidOutput =>
      AppErrorCode.chatDiagramInvalidOutput,
    DiagramRenderFailureType.upstreamRejected =>
      AppErrorCode.chatDiagramUpstreamRejected,
    DiagramRenderFailureType.transportOutcomeUnknown =>
      AppErrorCode.chatDiagramTransportOutcomeUnknown,
    DiagramRenderFailureType.processingFailure =>
      AppErrorCode.chatDiagramProcessingFailure,
  };

  @override
  Map<String, LogValue> get fields => {
    'diagramRenderType': LogValue.name(type),
  };

  @override
  String toString() => 'ChatDiagramRenderException: $message';
}

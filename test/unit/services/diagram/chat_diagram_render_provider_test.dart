// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/chat/data/providers/chat_diagram_render_provider.dart';
import 'package:unboundchat/services/diagram/diagram_cache_service.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';

class _FakeDiagramCacheService extends DiagramCacheService {
  @override
  Future<String?> get(bool isDark, String code) async => null;

  @override
  Future<void> put(bool isDark, String code, String svgContent) async {}
}

class _ThrowingDiagramRenderService extends DiagramRenderService {
  _ThrowingDiagramRenderService(this.failure)
    : super(cache: _FakeDiagramCacheService());

  final DiagramRenderException failure;

  @override
  Future<String> fetchMermaidSvg(String code, {bool isDark = false}) async {
    throw failure;
  }
}

const _colors = ChatDiagramColors(
  nodeFill: Colors.white,
  nodeStroke: Colors.black,
  textColor: Colors.black,
  edgeColor: Colors.grey,
  bgColor: Colors.white,
);

void main() {
  test('chat wrapper preserves the service discriminator', () async {
    final serviceFailure = DiagramRenderException(
      'transport outcome unknown',
      type: DiagramRenderFailureType.transportOutcomeUnknown,
    );
    final container = ProviderContainer(
      overrides: [
        diagramRenderServiceProvider.overrideWithValue(
          _ThrowingDiagramRenderService(serviceFailure),
        ),
      ],
    );
    addTearDown(container.dispose);

    final controller = container.read(chatDiagramRenderControllerProvider);

    await expectLater(
      controller.renderMermaid(
        'graph TD; A-->B',
        isDark: false,
        colors: _colors,
      ),
      throwsA(
        isA<ChatDiagramRenderException>()
            .having(
              (error) => error.type,
              'type',
              DiagramRenderFailureType.transportOutcomeUnknown,
            )
            .having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.chatDiagramTransportOutcomeUnknown,
            ),
      ),
    );
  });
}

// SPDX-License-Identifier: MIT
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:scrollable_positioned_list/src/viewport.dart';

void main() {
  testWidgets('zero-height viewport does not publish non-finite positions', (
    tester,
  ) async {
    final positions = ItemPositionsListener.create();

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(),
          child: PageStorage(
            bucket: PageStorageBucket(),
            child: Center(
              child: SizedBox(
                width: 240,
                height: 0,
                child: ScrollablePositionedList.builder(
                  itemCount: 1,
                  itemPositionsListener: positions,
                  itemBuilder: (_, _) => const SizedBox(height: 40),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      positions.itemPositions.value.every(
        (position) =>
            position.itemLeadingEdge.isFinite &&
            position.itemTrailingEdge.isFinite,
      ),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'viewport resolves more than ten corrections before painting a grown list',
    (tester) async {
      final correctionGate = _CorrectionGateController();
      final offset = ViewportOffset.fixed(0);
      late StateSetter rebuild;
      var itemCount = 1;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 240,
            height: 160,
            child: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return UnboundedViewport(
                  offset: offset,
                  slivers: <Widget>[
                    _CorrectionGateSliver(controller: correctionGate),
                    SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, index) => SizedBox(
                          key: ValueKey('item-$index'),
                          height: 40,
                          child: Text('Item $index'),
                        ),
                        childCount: itemCount,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Item 0'), findsOneWidget);

      // Grow the list and arm the correction gate in one frame. The upstream
      // fixed budget of 10 exits (or asserts in debug) before the second sliver
      // is laid out; the framework-parity budget of 10 * childCount resolves.
      correctionGate.arm(11);
      rebuild(() {
        itemCount = 2;
      });
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(correctionGate.remainingCorrections, 0);
      expect(find.text('Item 1'), findsOneWidget);

      // Exercise the same post-layout paths as the release crash cluster.
      final hitTestResult = HitTestResult();
      WidgetsBinding.instance.hitTestInView(
        hitTestResult,
        tester.getCenter(find.byType(UnboundedViewport)),
        tester.view.viewId,
      );
      expect(tester.takeException(), isNull);

      final semantics = tester.ensureSemantics();
      await tester.pump();
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );
}

class _CorrectionGateController {
  int remainingCorrections = 0;
  _RenderCorrectionGateSliver? _renderObject;

  void arm(int corrections) {
    remainingCorrections = corrections;
    _renderObject?.markNeedsLayout();
  }

  void attach(_RenderCorrectionGateSliver renderObject) {
    _renderObject = renderObject;
  }

  void detach(_RenderCorrectionGateSliver renderObject) {
    if (identical(_renderObject, renderObject)) _renderObject = null;
  }

  bool takeCorrection() {
    if (remainingCorrections == 0) return false;
    remainingCorrections -= 1;
    return true;
  }
}

class _CorrectionGateSliver extends LeafRenderObjectWidget {
  const _CorrectionGateSliver({required this.controller});

  final _CorrectionGateController controller;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderCorrectionGateSliver(controller);
  }

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCorrectionGateSliver renderObject,
  ) {
    renderObject.controller = controller;
  }
}

class _RenderCorrectionGateSliver extends RenderSliver {
  _RenderCorrectionGateSliver(this._controller) {
    _controller.attach(this);
  }

  _CorrectionGateController _controller;

  set controller(_CorrectionGateController value) {
    if (identical(value, _controller)) return;
    _controller.detach(this);
    _controller = value;
    _controller.attach(this);
    markNeedsLayout();
  }

  @override
  void dispose() {
    _controller.detach(this);
    super.dispose();
  }

  @override
  void performLayout() {
    geometry = _controller.takeCorrection()
        ? const SliverGeometry(scrollOffsetCorrection: 1)
        : SliverGeometry.zero;
  }
}

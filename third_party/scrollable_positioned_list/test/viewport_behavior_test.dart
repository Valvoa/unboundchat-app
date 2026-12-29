import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/src/positioned_list.dart';
import 'package:scrollable_positioned_list/src/viewport.dart';
import 'package:scrollable_positioned_list/src/wrapping.dart';

void main() {
  testWidgets('viewport reapplies its dimension on every layout',
      (tester) async {
    final offset = _TrackingViewportOffset();
    late StateSetter rebuild;
    var anchor = 0.0;

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 240,
            height: 160,
            child: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return UnboundedViewport(
                  anchor: anchor,
                  offset: offset,
                  slivers: const <Widget>[
                    SliverToBoxAdapter(child: SizedBox(height: 40)),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    final applicationsAfterFirstLayout = offset.viewportApplications;
    expect(applicationsAfterFirstLayout, greaterThan(0));
    expect(offset.lastViewportDimension, 160);

    rebuild(() {
      anchor = 0.25;
    });
    await tester.pump();

    expect(
        offset.viewportApplications, greaterThan(applicationsAfterFirstLayout));
    expect(offset.lastViewportDimension, 160);
    expect(tester.takeException(), isNull);
  });

  testWidgets('viewport budget scales with its child count', (tester) async {
    final correctionGate = _CorrectionGateController();
    final offset = ViewportOffset.fixed(0);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 240,
            height: 160,
            child: UnboundedViewport(
              offset: offset,
              slivers: <Widget>[
                _CorrectionGateSliver(controller: correctionGate),
                const SliverToBoxAdapter(child: SizedBox(height: 40)),
              ],
            ),
          ),
        ),
      ),
    );

    correctionGate.arm(11);
    await tester.pump();

    expect(correctionGate.remainingCorrections, 0);
    expect(tester.takeException(), isNull);
  });

  for (final shrinkWrap in <bool>[false, true]) {
    testWidgets(
      'pixel cache extent survives the Flutter API migration '
      '(shrinkWrap: $shrinkWrap)',
      (tester) async {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                width: 240,
                height: 160,
                child: PositionedList(
                  itemCount: 1,
                  itemBuilder: (context, index) => const SizedBox(height: 40),
                  cacheExtent: 321,
                  shrinkWrap: shrinkWrap,
                ),
              ),
            ),
          ),
        );

        final cacheExtent = shrinkWrap
            ? tester
                .renderObject<CustomRenderShrinkWrappingViewport>(
                  find.byType(CustomShrinkWrappingViewport),
                )
                .scrollCacheExtent
            : tester
                .renderObject<UnboundedRenderViewport>(
                  find.byType(UnboundedViewport),
                )
                .scrollCacheExtent;
        expect(
          cacheExtent,
          const ScrollCacheExtent.pixels(321),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}

class _TrackingViewportOffset extends ViewportOffset {
  int viewportApplications = 0;
  double? lastViewportDimension;
  double _pixels = 0;

  @override
  bool get allowImplicitScrolling => false;

  @override
  bool get hasPixels => true;

  @override
  double get pixels => _pixels;

  @override
  ScrollDirection get userScrollDirection => ScrollDirection.idle;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    return true;
  }

  @override
  bool applyViewportDimension(double viewportDimension) {
    viewportApplications += 1;
    lastViewportDimension = viewportDimension;
    return true;
  }

  @override
  void correctBy(double correction) {
    _pixels += correction;
  }

  @override
  Future<void> animateTo(
    double to, {
    required Duration duration,
    required Curve curve,
  }) async {
    jumpTo(to);
  }

  @override
  void jumpTo(double pixels) {
    _pixels = pixels;
    notifyListeners();
  }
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
}

class _RenderCorrectionGateSliver extends RenderSliver {
  _RenderCorrectionGateSliver(this._controller) {
    _controller.attach(this);
  }

  final _CorrectionGateController _controller;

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

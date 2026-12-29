# scrollable_positioned_list

> **UnboundChat vendored patch:** This is upstream version 0.3.8 with its
> pub.dev archive SHA-256
> `1b54d5f1329a1e263269abc9e2543d90806131aa14fe7c6062a8054d57249287` and its
> custom viewport kept in parity with Flutter 3.44's per-child layout-cycle
> budget and per-layout viewport-dimension update. Finite and zero-extent
> guards keep transient chat-list layouts from publishing invalid positions.
> Analyzer-only null-safety and current `ScrollCacheExtent` migrations preserve
> the same values, and the unused legacy `pedantic` dev dependency is removed.
> The patch prevents a fixed 10-cycle, debug-only failure from leaving slivers
> un-laid-out before release paint. Remove the override when upstream ships
> equivalent fixes.

A flutter list that allows scrolling to a specific item in the list.

Also allows determining what items are currently visible.

## Usage

A `ScrollablePositionedList` works much like the builder version of `ListView`
except that the list can be scrolled or jumped to a specific item.

### Example

A `ScrollablePositionedList` can be created with:

```dart
final ItemScrollController itemScrollController = ItemScrollController();
final ScrollOffsetController scrollOffsetController = ScrollOffsetController();
final ItemPositionsListener itemPositionsListener = ItemPositionsListener.create();
final ScrollOffsetListener scrollOffsetListener = ScrollOffsetListener.create()

ScrollablePositionedList.builder(
  itemCount: 500,
  itemBuilder: (context, index) => Text('Item $index'),
  itemScrollController: itemScrollController,
  scrollOffsetController: scrollOffsetController,
  itemPositionsListener: itemPositionsListener,
  scrollOffsetListener: scrollOffsetListener,
);
```

One then can scroll to a particular item with:

```dart
itemScrollController.scrollTo(
  index: 150,
  duration: Duration(seconds: 2),
  curve: Curves.easeInOutCubic);
```

or jump to a particular item with:

```dart
itemScrollController.jumpTo(index: 150);
```

One can monitor what items are visible on screen with:

```dart
itemPositionsListener.itemPositions.addListener(() => ...);
```

### Experimental APIs (subject to bugs and changes)

Changes in scroll position can be monitored with:

```dart
scrollOffsetListener.changes.listen((event) => ...)
```

see `ScrollSum` in [this test](test/scroll_offset_listener_test.dart) for an example of how the current offset can be 
calculated from the stream of scroll change deltas.  This feature is new and experimental.

Changes in scroll position in pixels, relative to the current scroll position, can be made with:

```dart
scrollOffsetController.animateScroll(offset: 100, duration: Duration(seconds: 1));
```

A full example can be found in the example folder.

--------------------------------------------------------------------------------

This is not an officially supported Google product.

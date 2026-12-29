// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

/// Materializes a lazy reversed row, then aligns its measured start.
///
/// Alignment uses the list's real bounds. A target near newest therefore stops
/// at newest instead of manufacturing space below the transcript. Navigation
/// may absorb late layout for one stable second, but never owns user scrolling.
class MessageStartScroll {
  MessageStartScroll({required this.items, required this.positions}) {
    positions.itemPositions.addListener(_scheduleCorrection);
  }

  final ItemScrollController items;
  final ItemPositionsListener positions;
  final ValueNotifier<bool> anchor = ValueNotifier(false);
  double viewportExtent = 0;
  double topInset = 0;
  double newestInset = 0;
  double? Function()? messageTop;
  double? Function()? viewportTop;
  int? _index;
  Duration _duration = const Duration(milliseconds: 1);
  int _revision = 0;
  bool _scheduled = false;
  bool _correcting = false;
  bool _disposed = false;
  Timer? _stableTimer;
  Timer? _deadline;
  double? _lastExtent;

  bool get isAnchored => anchor.value;
  bool get isScrolling => _correcting;
  int? get targetIndex => _index;

  /// Cancels both the settling window and all deferred navigation.
  void release() {
    _index = null;
    _revision++;
    _stableTimer?.cancel();
    _deadline?.cancel();
    if (!_disposed) anchor.value = false;
  }

  void updateIndex(int index) {
    if (_index == null || _index == index) return;
    _index = index;
    _scheduleCorrection();
  }

  void show(int index, {Duration duration = const Duration(milliseconds: 1)}) {
    if (_disposed) return;
    release();
    _index = index;
    _duration = duration;
    _lastExtent = null;
    anchor.value = true;
    // An endlessly changing media row must not hold navigation forever.
    _deadline = Timer(const Duration(seconds: 5), release);
    final revision = _revision;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (_disposed || revision != _revision || !items.isAttached) return;
      if (positions.itemPositions.value.any((row) => row.index == index)) {
        _scheduleCorrection();
      } else {
        _materialize(index, revision);
      }
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _materialize(int index, int revision) {
    _correcting = true;
    items.jumpTo(index: index, alignment: 0.5);
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _correcting = false;
      if (!_disposed && revision == _revision) _scheduleCorrection();
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void _scheduleCorrection() {
    if (_disposed || _index == null || _scheduled || _correcting) return;
    _scheduled = true;
    final revision = _revision;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (_disposed || revision != _revision || !items.isAttached) return;
      final index = _index;
      if (index == null) return;
      final visible = positions.itemPositions.value.where(
        (position) => position.index == index,
      );
      if (visible.isEmpty) {
        _materialize(index, revision);
        return;
      }
      final position = visible.first;
      final extent = position.itemTrailingEdge - position.itemLeadingEdge;
      if (_lastExtent == null || (extent - _lastExtent!).abs() > 0.001) {
        _lastExtent = extent;
        _stableTimer?.cancel();
        _stableTimer = Timer(const Duration(seconds: 1), release);
      }
      final top = messageTop?.call();
      final viewport = viewportTop?.call();
      final delta = top != null && viewport != null && viewportExtent > 0
          ? (top - viewport - topInset) / viewportExtent
          : 1 - position.itemTrailingEdge;
      if (delta.abs() < 0.001) return;
      final newest = positions.itemPositions.value.where(
        (row) => row.index == 0,
      );
      if (newest.isNotEmpty &&
          viewportExtent > 0 &&
          newest.first.itemLeadingEdge + delta > newestInset / viewportExtent) {
        // jumpTo changes the lazy list's viewport anchor too. Rebase on newest
        // when there is too little newer content to top-align this target.
        final restsAtNewest =
            (newest.first.itemLeadingEdge - newestInset / viewportExtent)
                .abs() <
            0.001;
        // Already clamped: another jump would only undo a reader's scroll.
        if (restsAtNewest) return;
        _correcting = true;
        if (_duration > const Duration(milliseconds: 1)) {
          final duration = _duration;
          _duration = const Duration(milliseconds: 1);
          // Newest is already measured, so its padding can be included in
          // direct pixel scrolling without a second lazy-list transition.
          items
              .scrollTo(
                index: 0,
                alignment: newestInset / viewportExtent,
                duration: duration,
              )
              .whenComplete(() => _correcting = false);
        } else {
          items.jumpTo(index: 0, alignment: 0);
          SchedulerBinding.instance.addPostFrameCallback((_) {
            _correcting = false;
          });
          SchedulerBinding.instance.scheduleFrame();
        }
        return;
      }
      _correcting = true;
      final duration = _duration;
      // Late size changes settle quickly; only the requested navigation uses
      // the caller's duration.
      _duration = const Duration(milliseconds: 1);
      // Once measured, scrollTo uses pixel arithmetic (including oversized
      // rows) and clamps at the actual newest edge. No synthetic list items.
      items
          .scrollTo(
            index: index,
            alignment: position.itemLeadingEdge + delta,
            // SPL requires a positive duration for measured pixel alignment.
            duration: duration == Duration.zero
                ? const Duration(milliseconds: 1)
                : duration,
          )
          .whenComplete(() {
            _correcting = false;
            // If the target cannot reach top, we are at the edge. Wait for an
            // extent change rather than repeatedly trying the same alignment.
          });
    });
    SchedulerBinding.instance.scheduleFrame();
  }

  void dispose() {
    if (_disposed) return;
    release();
    _disposed = true;
    positions.itemPositions.removeListener(_scheduleCorrection);
    anchor.dispose();
  }
}

// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

import '../../../../core/config/spacing.dart';

/// Navigation contract shared by the ordinary and Hermes transcripts.
abstract interface class JumpToLatestSource {
  ValueListenable<bool> get showLatest;
  void scrollToLatest();
}

/// Pixel distance to the newest edge in a reversed, lazily laid out list.
double latestDistance({
  required Iterable<ItemPosition> positions,
  required int? targetIndex,
  required double? extentBefore,
  required double newestInset,
  required double viewportExtent,
}) {
  if (targetIndex != null &&
      !positions.any((position) => position.index == targetIndex)) {
    // A previous frame cannot establish the new jump's coordinate origin.
    return double.infinity;
  }
  final newest = positions.where((position) => position.index == 0);
  if (newest.isEmpty) {
    final distance = extentBefore ?? 0;
    return distance > 0 ? distance : double.infinity;
  }
  return newestInset - newest.first.itemLeadingEdge * viewportExtent;
}

/// Both transcripts expose Latest only beyond the same pixel boundary.
bool showsLatest(double distance) => distance > AppLayout.jumpToLatestAfter;

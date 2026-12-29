// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

/// Keeps the accessibility geometry of a route that stays mounted while other
/// routes cover it.
///
/// Flutter 3.44.5 drops a semantics geometry invalidation when the moved
/// render object has no semantics parent data. That is the case for every
/// render object between a covered route (offstage under a page, or behind a
/// sheet's barrier) and the nearest semantics boundary below it. A banner that
/// resizes or moves part of the covered route therefore never reaches its
/// accessibility tree. When the route returns, only nodes whose size changed
/// are rebuilt, so same-size controls keep their old position and TalkBack
/// targets the wrong place (N5, N12).
///
/// A boundary at the route root stops that dirty walk inside the route. The
/// pipeline then keeps updating the route's subtree while it is covered, and
/// the root itself never moves relative to its route.
class RetainedRouteSemantics extends StatelessWidget {
  const RetainedRouteSemantics({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      // Match the route scope: descendants stay separate nodes instead of
      // merging into this unlabeled boundary.
      explicitChildNodes: true,
      child: child,
    );
  }
}

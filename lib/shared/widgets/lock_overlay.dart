// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

/// Covers [child] with [lock] instead of replacing it.
///
/// App lock engages on a lifecycle pause, which is exactly when the app is
/// most likely to have work in flight — a file picker awaiting its result, an
/// unsent draft, a streaming response. Swapping the subtree out for the lock
/// screen unmounts all of it, so the picker's `await` resolves into a dead
/// widget and its result is discarded by the caller's `mounted` guard.
/// Keeping the subtree mounted under an opaque cover means the
/// user comes back to the app they left.
/// The cover stays opaque through the verified-unlock exit. It is removed only
/// when that exit ends, so the app never appears early behind its animation.
///
/// This widget is mounted in both states and toggles [locked] rather than
/// being introduced when the lock engages. That is load-bearing, not
/// stylistic: wrapping the app only while locked would change the child's
/// ancestry, and Flutter reparents an element with fresh state — reintroducing
/// the teardown this exists to prevent. Only the [lock] slot swaps, so the
/// lock surface is absent (and its biometric prompt unarmed) while the app is
/// open, except for the brief verified-unlock exit retained by [retain].
///
/// [lock] must paint an opaque full-bleed background; nothing here dims or
/// hides the content on its own. What this does guarantee is that the covered
/// subtree cannot be touched, cannot hold focus (so keystrokes meant for a PIN
/// pad never reach a hidden composer), and is invisible to assistive
/// technology while the lock is up.
class LockOverlay extends StatefulWidget {
  const LockOverlay({
    super.key,
    required this.locked,
    required this.child,
    required this.lock,
  });

  /// Whether the lock surface is currently covering [child].
  final bool locked;

  /// The app content. Stays mounted across the lock, keeps its state.
  final Widget child;

  /// Builds the opaque lock surface while locked or finishing its exit.
  final WidgetBuilder lock;

  /// Retains the lock surface until an authenticated exit finishes.
  static VoidCallback retain(BuildContext context) {
    final owner = context
        .getInheritedWidgetOfExactType<_LockOverlayRetention>()
        ?.owner;
    return owner?._retain() ?? () {};
  }

  /// Captures input ownership for asynchronous work begun by protected content.
  /// A later lock invalidates the capture even after the cover is removed.
  static bool Function() captureInputAdmission(BuildContext context) {
    final owner = context.findAncestorStateOfType<_LockOverlayState>();
    if (owner == null) return () => true;
    final generation = owner._generation;
    return () =>
        owner.mounted &&
        owner._generation == generation &&
        !owner.widget.locked &&
        owner._retainers == 0;
  }

  /// Captures a painted, unlocked owner for work that requires bare content.
  static bool Function()? captureStrictInputAdmission(BuildContext context) {
    final owner = context.findAncestorStateOfType<_LockOverlayState>();
    if (owner == null || !owner._isUncovered) return null;
    final generation = owner._generation;
    return () =>
        owner._generation == generation &&
        owner._isUncovered &&
        context.mounted &&
        identical(context.findAncestorStateOfType<_LockOverlayState>(), owner);
  }

  @override
  State<LockOverlay> createState() => _LockOverlayState();
}

class _LockOverlayState extends State<LockOverlay> {
  int _retainers = 0;
  int _generation = 0;
  bool _uncoveredFramePainted = false;

  bool get _isUncovered =>
      mounted && !widget.locked && _retainers == 0 && _uncoveredFramePainted;

  @override
  void didUpdateWidget(LockOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.locked && !oldWidget.locked) {
      _generation++;
      _retainers = 0;
    }
  }

  VoidCallback _retain() {
    final generation = _generation;
    setState(() => _retainers++);
    var released = false;
    return () {
      if (released) return;
      released = true;
      if (mounted && generation == _generation && _retainers > 0) {
        setState(() => _retainers--);
      }
    };
  }

  @override
  Widget build(BuildContext context) {
    final covered = widget.locked || _retainers > 0;
    if (covered) {
      _uncoveredFramePainted = false;
    } else if (!_uncoveredFramePainted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !widget.locked && _retainers == 0) {
          _uncoveredFramePainted = true;
        }
      });
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeSemantics(
          excluding: covered,
          child: ExcludeFocus(
            excluding: covered,
            child: IgnorePointer(ignoring: covered, child: widget.child),
          ),
        ),
        if (covered)
          KeyedSubtree(
            key: ValueKey(_generation),
            child: _LockOverlayRetention(
              owner: this,
              child: Builder(builder: widget.lock),
            ),
          )
        else
          const SizedBox.shrink(),
      ],
    );
  }
}

class _LockOverlayRetention extends InheritedWidget {
  const _LockOverlayRetention({required this.owner, required super.child});

  final _LockOverlayState owner;

  @override
  bool updateShouldNotify(_LockOverlayRetention oldWidget) =>
      owner != oldWidget.owner;
}

import 'package:flutter/widgets.dart';

/// Flutter made [IconData] a `final class`, so the original
/// PhosphorIconData / PhosphorFlatIconData / PhosphorDuotoneIconData subclasses
/// no longer compile. Icons are now plain [IconData]; these typedefs preserve
/// the public type names used across the package and by consumers.
typedef PhosphorIconData = IconData;
typedef PhosphorFlatIconData = IconData;
typedef PhosphorDuotoneIconData = IconData;

import 'package:flutter/widgets.dart';

/// Flutter made [IconData] a `final class`; the original LucideIconData subclass
/// no longer compiles. Icons are now plain [IconData]. Typedef kept for any
/// external references.
typedef LucideIconData = IconData;

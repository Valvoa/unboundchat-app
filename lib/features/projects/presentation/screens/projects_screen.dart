// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'runtime_projects_screen.dart';

/// Opens the unified Projects screen from the existing navigation route.
class ProjectsScreen extends StatelessWidget {
  /// Creates the Projects route body.
  const ProjectsScreen({super.key});

  @override
  Widget build(BuildContext context) => const RuntimeProjectsScreen();
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';

/// Calm, scrollable recovery context for the Hermes transcript.
class HermesRecoveryNotice extends StatelessWidget {
  const HermesRecoveryNotice({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      key: const ValueKey('hermes-recovery-notice'),
      container: true,
      label: message,
      excludeSemantics: true,
      child: Align(
        alignment: AlignmentDirectional.center,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              borderRadius: AppRadius.rL,
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

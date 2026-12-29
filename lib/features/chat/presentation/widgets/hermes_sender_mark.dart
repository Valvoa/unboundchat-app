// SPDX-License-Identifier: MIT
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

const double _markSize = 22;
const double _markTint = 0.18;

/// The small Hermes avatar that marks who is speaking.
///
/// One widget for both places it appears — the sender header above a Hermes
/// message and the live "Hermes is typing…" notice above the composer — so the
/// notice always lines up with, and looks exactly like, the message it is
/// about to become. Decorative: the adjacent label names the sender.
class HermesSenderMark extends StatelessWidget {
  const HermesSenderMark({super.key});

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Container(
      width: _markSize,
      height: _markSize,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: chroma.pSelf.withValues(alpha: _markTint),
        borderRadius: AppRadius.rS,
      ),
      child: Text(
        AgentIdentityScope.profileOf(context).engineName[0],
        style: AppTypography.compactLabel.copyWith(color: chroma.pSelf),
      ),
    );
  }
}

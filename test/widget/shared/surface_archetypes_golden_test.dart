// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} surface archetypes golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            home: const _SurfaceArchetypeGallery(),
          );

          await expectLater(
            find.byKey(const ValueKey('surface-archetype-gallery')),
            matchesGoldenFile(
              'goldens/surface_archetypes_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }
}

class _SurfaceArchetypeGallery extends StatelessWidget {
  const _SurfaceArchetypeGallery();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: AppCanvas(
        tone: AppCanvasTone.atmospheric,
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 700;
              final horizontal = compact ? AppSpacing.l : AppSpacing.xxl;
              return SingleChildScrollView(
                key: const ValueKey('surface-archetype-gallery'),
                padding: EdgeInsets.fromLTRB(
                  horizontal,
                  compact ? AppSpacing.l : AppSpacing.xl,
                  horizontal,
                  AppSpacing.xl,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 1040),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Calm structure. Electric intent.',
                          style: AppTypography.displaySerif.copyWith(
                            color: context.chroma.textPrimary,
                            fontSize: compact ? 30 : 40,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s),
                        Text(
                          'Opaque semantic depth with one restrained accent.',
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(color: context.chroma.textSecondary),
                        ),
                        const SizedBox(height: AppSpacing.xl),
                        _SurfaceGrid(compact: compact),
                        const SizedBox(height: AppSpacing.xl),
                        Text(
                          'Overlay archetypes',
                          style: Theme.of(context).textTheme.titleMedium
                              ?.copyWith(color: context.chroma.textPrimary),
                        ),
                        const SizedBox(height: AppSpacing.m),
                        _OverlayArchetypes(compact: compact),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _SurfaceGrid extends StatelessWidget {
  const _SurfaceGrid({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final gap = compact ? AppSpacing.s : AppSpacing.m;
        final columns = compact ? 2 : 4;
        final width = (constraints.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            _SurfaceSpecimen(
              width: width,
              level: AppSurfaceLevel.chrome,
              label: 'Chrome',
              detail: 'Navigation and bars',
              icon: Icons.view_sidebar_outlined,
            ),
            _SurfaceSpecimen(
              width: width,
              level: AppSurfaceLevel.panel,
              label: 'Panel',
              detail: 'Grouped content',
              icon: Icons.dashboard_outlined,
            ),
            _SurfaceSpecimen(
              width: width,
              level: AppSurfaceLevel.raised,
              label: 'Raised',
              detail: 'Focused work',
              icon: Icons.layers_outlined,
            ),
            _SurfaceSpecimen(
              width: width,
              level: AppSurfaceLevel.accent,
              label: 'Accent',
              detail: 'Selective intent',
              icon: Icons.bolt_rounded,
            ),
          ],
        );
      },
    );
  }
}

class _SurfaceSpecimen extends StatelessWidget {
  const _SurfaceSpecimen({
    required this.width,
    required this.level,
    required this.label,
    required this.detail,
    required this.icon,
  });

  final double width;
  final AppSurfaceLevel level;
  final String label;
  final String detail;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return AppSurface(
      level: level,
      constraints: BoxConstraints.tightFor(width: width, height: 112),
      padding: const EdgeInsets.all(AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 22, color: context.chroma.accentInk),
          const Spacer(),
          Text(
            label,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: context.chroma.textPrimary,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            detail,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: context.chroma.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _OverlayArchetypes extends StatelessWidget {
  const _OverlayArchetypes({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.all(compact ? AppSpacing.m : AppSpacing.xl),
      decoration: BoxDecoration(
        color: context.chroma.scrim,
        borderRadius: AppRadius.rL,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            flex: 5,
            child: AppSurface(
              level: AppSurfaceLevel.overlay,
              padding: const EdgeInsets.all(AppSpacing.m),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Dialog',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(
                    compact
                        ? 'A clear decision.'
                        : 'A clear, bounded decision surface.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.m),
                  Align(
                    alignment: Alignment.centerRight,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.m,
                        vertical: AppSpacing.s,
                      ),
                      decoration: BoxDecoration(
                        color: context.chroma.accent,
                        borderRadius: AppRadius.rPill,
                      ),
                      child: Text(
                        'Continue',
                        style: Theme.of(context).textTheme.labelMedium
                            ?.copyWith(
                              color: context.chroma.onAccent,
                              fontWeight: FontWeight.w700,
                            ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(width: compact ? AppSpacing.s : AppSpacing.m),
          Expanded(
            flex: 3,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppSurface(
                  level: AppSurfaceLevel.overlay,
                  borderRadius: AppRadius.rM,
                  padding: const EdgeInsets.all(AppSpacing.s),
                  child: const _MiniRows(labels: ['Menu', 'Rename', 'Archive']),
                ),
                const SizedBox(height: AppSpacing.s),
                const AppSurface(
                  level: AppSurfaceLevel.panel,
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(AppRadius.xl),
                  ),
                  padding: EdgeInsets.all(AppSpacing.s),
                  child: _MiniRows(labels: ['Sheet', 'Choose an option']),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MiniRows extends StatelessWidget {
  const _MiniRows({required this.labels});

  final List<String> labels;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var index = 0; index < labels.length; index++) ...[
          Text(
            labels[index],
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: index == 0
                  ? context.chroma.textPrimary
                  : context.chroma.textSecondary,
              fontWeight: index == 0 ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
          if (index != labels.length - 1)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Divider(height: 1, color: context.chroma.borderSubtle),
            ),
        ],
      ],
    );
  }
}

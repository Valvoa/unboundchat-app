// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show NumberFormat;

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../core/widgets/section_header.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../shared/widgets/open_rail/kit/kicker.dart';
import '../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../shared/widgets/open_rail/kit/pixel_meter.dart';
import '../../../shared/widgets/open_rail/kit/radio_card.dart';
import '../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../settings/presentation/widgets/dialog_primitives.dart';
import '../../settings/presentation/widgets/settings_card.dart';
import '../../settings/presentation/widgets/settings_toggle_row.dart';
import '../data/byoc_setup_controller.dart';
import '../domain/byoc_setup.dart';

/// Keep primary actions at the shared touch size on desktop as well.
const byocTouchButtonStyle = ButtonStyle(visualDensity: VisualDensity.standard);

/// Kicker "Step n of [total]", the step title, and a segment meter.
class ByocStepHeader extends StatelessWidget {
  const ByocStepHeader({
    required this.step,
    required this.title,
    this.total = 4,
    super.key,
  });

  final int step;
  final int total;
  final String title;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        0,
        AppSpacing.l,
        AppSpacing.m,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Kicker(l.byocStepOf(step, total)),
          const SizedBox(height: AppSpacing.s),
          Semantics(
            header: true,
            child: Text(
              title,
              style: AppTypography.screenTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          SegmentMeter(
            filled: step,
            segments: total,
            semanticLabel: l.byocStepOf(step, total),
          ),
        ],
      ),
    );
  }
}

/// Secret entry is local to this widget and cleared before starting validation.
class ByocTokenForm extends StatefulWidget {
  const ByocTokenForm({super.key, required this.model, this.problem});
  final Widget? problem;
  final ByocSetupController model;
  @override
  State<ByocTokenForm> createState() => _ByocTokenFormState();
}

class _ByocTokenFormState extends State<ByocTokenForm>
    with WidgetsBindingObserver {
  final _text = TextEditingController();
  bool _remember = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _text.clear();
    }
  }

  @override
  void didUpdateWidget(covariant ByocTokenForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model == widget.model) return;
    _text.clear();
    _remember = false;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _text.clear();
    _text.dispose();
    super.dispose();
  }

  Future<void> _validate() async {
    final token = _text.text;
    _text.clear();
    FocusScope.of(context).unfocus();
    await widget.model.validateToken(token, remember: _remember);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final busy = widget.model.busy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          // The themed form field, not the 40-px KeyField: a token field is
          // a primary target and keeps the 44-px minimum.
          child: TextField(
            key: const ValueKey('byoc-token'),
            controller: _text,
            enabled: !busy,
            decoration: InputDecoration(labelText: l.byocTokenLabel),
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            autofillHints: const [],
            textDirection: TextDirection.ltr,
            style: AppTypography.mono.copyWith(
              color: context.chroma.textPrimary,
            ),
            onSubmitted: (_) => _validate(),
          ),
        ),
        const SizedBox(height: AppSpacing.m),
        SettingsCard(
          children: [
            SettingsToggleRow(
              key: const ValueKey('byoc-remember'),
              icon: AppIcons.key,
              title: l.byocRemember,
              value: _remember,
              onChanged: busy
                  ? null
                  : (value) => setState(() => _remember = value),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.l),
        ?widget.problem,
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: CtaButton(
            key: const ValueKey('byoc-validate'),
            label: l.continueButton,
            busy: busy,
            onPressed: busy ? null : _validate,
          ),
        ),
      ],
    );
  }
}

/// Only compatible API quotes appear. A saved operation cannot change its plan.
///
/// Region as pills (few, short names), size as radio cards with the monthly
/// price, then a summary of exactly what "Create server" will start paying
/// for, and the automatic-pairing disclosure.
class ByocPlanForm extends StatelessWidget {
  const ByocPlanForm({super.key, required this.model});
  final ByocSetupController model;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final selected = model.selected!;
    final regions = {
      for (final offer in model.offers) offer.region: offer.regionName,
    };
    final sizes = model.offers
        .where((o) => o.region == selected.region)
        .toList();
    final locale = Localizations.localeOf(context).toString();
    String price(ByocOffer offer) => NumberFormat.simpleCurrency(
      locale: locale,
      name: offer.currency,
    ).format(offer.monthly);
    final numbers = NumberFormat.decimalPattern(locale);
    String sizeLabel(ByocOffer offer) => l.byocHardware(
      numbers.format(offer.cores),
      numbers.format(offer.memoryGb),
    );
    final locked = model.busy || model.hasSavedPlan;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l.byocRegion),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: Wrap(
            spacing: AppSpacing.s,
            runSpacing: AppSpacing.s,
            children: [
              for (final entry in regions.entries)
                PillChip(
                  key: ValueKey('byoc-region-${entry.key}'),
                  label: entry.value,
                  on: entry.key == selected.region,
                  onTap: locked
                      ? null
                      : () => model.select(
                          model.offers.firstWhere((o) => o.region == entry.key),
                        ),
                ),
            ],
          ),
        ),
        SectionHeader(label: l.byocSize),
        for (final offer in sizes)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              AppSpacing.l,
              0,
              AppSpacing.l,
              AppSpacing.s,
            ),
            child: IgnorePointer(
              ignoring: locked,
              child: RadioCard<ByocOffer>(
                key: ValueKey('byoc-size-${offer.region}-${offer.size}'),
                value: offer,
                groupValue: selected,
                title: sizeLabel(offer),
                subtitle: l.byocMonthlyCost(price(offer)),
                onChanged: model.select,
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.m),
        SettingsCard(
          children: [
            Padding(
              key: const ValueKey('byoc-plan-summary'),
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l.byocPlanSummary,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    l.byocMonthlyCost(price(selected)),
                    style: AppTypography.screenTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    '${model.providerName} · ${selected.regionName} · '
                    '${sizeLabel(selected)}',
                    style: AppTypography.controlValue.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.m),
                  Text(
                    l.byocCostHelp,
                    style: AppTypography.note.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.m),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: AppCallout(
            key: const ValueKey('byoc-auto-pair-notice'),
            tone: CalloutTone.info,
            icon: AppIcons.shield,
            message: l.byocAutoPairNotice,
          ),
        ),
      ],
    );
  }
}

/// Where giving the new Hermes its model stands, after pairing.
enum ByocModelProgress { pending, connecting, connected }

/// The provisioning steps with done / current / waiting marks, ending with
/// the model hand-over when [model] is set. A failure marks the current step
/// instead of hiding where it stopped.
class ByocProgressSteps extends StatelessWidget {
  const ByocProgressSteps({
    required this.progress,
    this.failed,
    this.model,
    this.active = true,
    super.key,
  });

  final SetupProgress progress;
  final SetupProblem? failed;
  final ByocModelProgress? model;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    if (progress == SetupProgress.deleting) {
      return Semantics(
        liveRegion: true,
        child: SettingsCard(
          children: [
            _StepRow(
              label: active && failed == null
                  ? l.byocDeleting
                  : l.byocDeleteServer,
              state: failed != null
                  ? _StepState.failed
                  : active
                  ? _StepState.current
                  : _StepState.waiting,
            ),
          ],
        ),
      );
    }
    final current = switch (model) {
      ByocModelProgress.connecting => 3,
      ByocModelProgress.connected => 4,
      _ => switch (progress) {
        SetupProgress.creating => 0,
        SetupProgress.booting => 1,
        SetupProgress.waiting || SetupProgress.deleting => 2,
      },
    };
    final labels = [
      l.byocStepCreateServer,
      l.byocStepStartServer,
      l.byocStepConnect,
      if (model != null) l.byocStepConnectModel,
    ];
    return Semantics(
      liveRegion: true,
      label: switch (progress) {
        _ when model == ByocModelProgress.connecting => l.byocStepConnectModel,
        SetupProgress.creating => l.byocCreating,
        SetupProgress.booting => l.byocBooting,
        SetupProgress.waiting => l.byocWaiting,
        SetupProgress.deleting => l.byocDeleting,
      },
      child: SettingsCard(
        children: [
          for (var i = 0; i < labels.length; i++)
            _StepRow(
              label: labels[i],
              state: i < current
                  ? _StepState.done
                  : i > current
                  ? _StepState.waiting
                  : failed != null
                  ? _StepState.failed
                  : active
                  ? _StepState.current
                  : _StepState.waiting,
            ),
        ],
      ),
    );
  }
}

enum _StepState { done, current, failed, waiting }

class _StepRow extends StatelessWidget {
  const _StepRow({required this.label, required this.state});

  final String label;
  final _StepState state;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final mark = switch (state) {
      _StepState.done => Icon(AppIcons.check, size: 18, color: c.success),
      _StepState.current => const PixelHopIndicator(scale: .6),
      _StepState.failed => Icon(AppIcons.warning, size: 18, color: c.warning),
      _StepState.waiting => DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: c.borderStrong, width: 1.5),
          borderRadius: BorderRadius.circular(3),
        ),
        child: const SizedBox.square(dimension: 10),
      ),
    };
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 52),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          children: [
            SizedBox.square(dimension: 24, child: Center(child: mark)),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Text(
                label,
                style: AppTypography.settingsTitle.copyWith(
                  color: state == _StepState.waiting
                      ? c.textTertiary
                      : c.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One fact about a created resource: label, then a selectable mono value.
class ByocDetailRow extends StatelessWidget {
  const ByocDetailRow({required this.label, required this.value, super.key});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.l,
      vertical: AppSpacing.m,
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 84,
          child: Text(
            label,
            style: AppTypography.settingsTitle.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.m),
        Expanded(
          child: SelectableText(
            value,
            textDirection: TextDirection.ltr,
            style: AppTypography.mono.copyWith(
              color: context.chroma.textPrimary,
              fontSize: 12.5,
            ),
          ),
        ),
      ],
    ),
  );
}

/// All errors are fixed localized copy, never provider bodies or exception text.
String byocProblemText(
  AppLocalizations l,
  SetupProblem problem, {
  String provider = '',
}) => switch (problem) {
  SetupProblem.invalidToken => l.byocInvalidToken,
  SetupProblem.permissions => l.byocPermissions,
  SetupProblem.quota => l.byocQuota,
  SetupProblem.agentLimitReached => l.bootAgentLimitReached,
  SetupProblem.guestQuotaDevice => l.bootGuestQuotaDevice,
  SetupProblem.guestQuotaNetwork => l.bootGuestQuotaNetwork,
  SetupProblem.guestQuotaGlobal => l.bootGuestQuotaGlobal,
  SetupProblem.rateLimited => l.byocRateLimited,
  SetupProblem.unavailable => l.byocUnavailable,
  SetupProblem.relayLimit ||
  SetupProblem.relayUnavailable => l.byocNothingCreated(provider),
  SetupProblem.stoppedBeforeCreate => l.byocStoppedBeforeCreate(provider),
  SetupProblem.bootstrap => l.byocBootReasonOther,
  SetupProblem.unknown => l.byocUnknown,
  SetupProblem.timedOut => l.byocTimedOut,
  SetupProblem.conflict => l.byocConflict,
  SetupProblem.storage => l.byocStorageError,
};

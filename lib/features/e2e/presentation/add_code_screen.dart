// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import 'package:unboundchat/l10n/app_localizations.dart';
import '../application/add_code_display.dart';
import '../application/add_code_input.dart';
import 'add_code_input_formatter.dart';

const _safetyCode = '4F2A-91C3-7DE0';
const _placeholder = 'XXXX-XXXX-XXXX-XXXX';
const _touchStyle = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size.square(AppLayout.hitTarget)),
  visualDensity: VisualDensity.standard,
);

/// Owner-approved projection states; protocol consent belongs to the controller.
enum AddCodeFrame {
  a1,
  a2Waiting,
  a2,
  a3,
  b0,
  b1Empty,
  b1Filled,
  b1Error,
  b2,
  b3,
  b3b,
  b4,
  b4Upgrade,
  aUnknown,
  a3Cancelled,
  bPending,
  bRejected,
  bScan,
  aPeerCancelled,
  aExpired,
}

class _Copy {
  const _Copy(this.l, this.expires);
  final AppLocalizations l;
  final String expires;
  String get add => l.addCodeAdd;
  String get yourCode => l.addCodeYourCode;
  String get instructions => l.addCodeInstructions;
  String get waiting => l.addCodeWaiting;
  String get compareTitle => l.addCodeCompareTitle;
  String get compareHelp => l.addCodeCompareHelp;
  String get match => l.addCodeMatch;
  String get mismatch => l.addCodeMismatch;
  String get caution => l.addCodeCaution;
  String get added => l.addCodeAdded;
  String get addedHelp => l.addCodeAddedHelp;
  String get otherDevice => l.addCodeOtherDevice;
  String get otherDeviceHelp => l.addCodeOtherDeviceHelp;
  String get enter => l.addCodeEnter;
  String get findCode => l.addCodeFindCode;
  String get typo => l.addCodeTypo;
  String get checking => l.addCodeChecking;
  String get confirmHelp => l.addCodeConfirmHelp;
  String get confirmMatch => l.addCodeConfirmMatch;
  String get failed => l.addCodeFailed;
  String get newCode => l.addCodeNewCode;
  String get waitB => l.addCodeWaitB;
  String get upgrade => l.addCodeUpgrade;
  String get copy => l.copy;
  String get paste => l.addCodePaste;
  String get cancel => l.cancel;
  String get done => l.runtimeTasksViewDone;
  String get server => l.addCodeServer;
  String get next => l.continueButton;
}

Widget _gutter(Widget child) => Padding(
  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
  child: child,
);

Widget _card(List<Widget> children) => SettingsCard(
  dividers: false,
  children: [
    Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  ],
);

// BigCode scales its display down on narrow screens. This uses the same token
// and fit policy while retaining a real selectable string / editable field.
TextStyle _codeStyle(BuildContext context, double width) {
  final painter = TextPainter(
    text: const TextSpan(text: _safetyCode, style: AppTypography.bigCode),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final fit = math.min(1.0, (width - AppSpacing.s) / painter.width);
  painter.dispose();
  return AppTypography.bigCode.copyWith(
    fontSize: AppTypography.bigCode.fontSize! * fit,
    letterSpacing: AppTypography.bigCode.letterSpacing! * fit,
    color: context.chroma.textPrimary,
  );
}

Widget _code(String value) => LayoutBuilder(
  builder: (context, constraints) => SelectableText(
    value,
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
    style: _codeStyle(context, constraints.maxWidth),
    maxLines: 1,
  ),
);

// Share the field's padding/caret allowance so A1 and B1 retain identical type.
// At increased text scale only tracking tightens; the 30px font never shrinks.
TextStyle _deviceCodeStyle(BuildContext context, double width) {
  final available = width - AppSpacing.m * 2 - AppSpacing.l;
  final painter = TextPainter(
    text: const TextSpan(text: 'XXXX-XXXX', style: AppTypography.bigCode),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final tracking = AppTypography.bigCode.letterSpacing!;
  final fittedTracking = tracking - math.max(0, painter.width - available) / 9;
  painter.dispose();
  return AppTypography.bigCode.copyWith(
    letterSpacing: fittedTracking,
    color: context.chroma.textPrimary,
  );
}

String _deviceCodeLines(
  BuildContext context,
  String value,
  TextStyle style,
  double width,
) {
  final painter = TextPainter(
    text: TextSpan(text: value, style: style),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final fits = painter.width <= width - AppSpacing.m * 2 - AppSpacing.s;
  painter.dispose();
  if (fits) return value;
  final groups = value.split('-');
  return '${groups.take(2).join('-')}\n${groups.skip(2).join('-')}';
}

Widget _deviceCodeDisplay(String deviceCode) => LayoutBuilder(
  builder: (context, constraints) {
    final style = _deviceCodeStyle(context, constraints.maxWidth);
    return SelectableText(
      _deviceCodeLines(context, deviceCode, style, constraints.maxWidth),
      semanticsLabel: deviceCode,
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      style: style,
    );
  },
);

Widget _body(BuildContext context, String text, {bool secondary = false}) =>
    Text(
      text,
      style: (secondary ? AppTypography.note : AppTypography.chatBody).copyWith(
        color: secondary
            ? context.chroma.textSecondary
            : context.chroma.textPrimary,
      ),
    );

Widget _waiting(BuildContext context, String label, {String? expires}) =>
    Semantics(
      liveRegion: true,
      child: Row(
        children: [
          const PixelHopIndicator(scale: .6),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              label,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
          ),
          if (expires != null) ...[
            const SizedBox(width: AppSpacing.s),
            Text(
              expires,
              style: AppTypography.note.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );

/// Exact approved add-device card composition, shared by both device flows.
class AddCodeScreen extends StatefulWidget {
  const AddCodeScreen({
    required this.screen,
    this.deviceCode = '',
    this.offerUnavailable = false,
    this.onScan,
    this.onEnterCode,
    this.sas = '',
    this.remaining = Duration.zero,
    this.input,
    this.onChanged,
    this.onPrimary,
    this.onServer,
    this.onMismatch,
    this.onCancel,
    this.onCopy,
    this.onPaste,
    this.onNewCode,
    this.onDone,
    this.onPresented,
    this.onRemove,
    this.automatic = false,
    this.codeAlreadyUsed = false,
    this.historyTooLong = false,
    this.verifiedDeviceName,
    super.key,
  });
  final AddCodeFrame screen;
  final bool automatic;
  final bool codeAlreadyUsed;
  final bool historyTooLong;
  final String? verifiedDeviceName;
  final bool offerUnavailable;
  final VoidCallback? onScan, onEnterCode;
  final String deviceCode, sas;
  final Duration remaining;
  final TextEditingController? input;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onPrimary,
      onServer,
      onMismatch,
      onCancel,
      onCopy,
      onPaste,
      onNewCode,
      onDone,
      onPresented;
  final VoidCallback? onRemove;

  @override
  State<AddCodeScreen> createState() => _AddCodeScreenState();
}

class _AddCodeScreenState extends State<AddCodeScreen> {
  AddCodeFrame get screen => widget.screen;
  String get deviceCode => widget.deviceCode;
  String get sas => widget.sas;
  Duration get remaining => widget.remaining;
  TextEditingController? get input => widget.input;
  ValueChanged<String>? get onChanged => widget.onChanged;
  VoidCallback? get onPrimary => widget.onPrimary;
  VoidCallback? get onMismatch => widget.onMismatch;
  VoidCallback? get onCancel => widget.onCancel;
  VoidCallback? get onCopy => widget.onCopy;
  VoidCallback? get onPaste => widget.onPaste;
  VoidCallback? get onNewCode => widget.onNewCode;
  VoidCallback? get onDone => widget.onDone;
  (AddCodeFrame, String)? _presented;

  void _submitInput() {
    if (screen != AddCodeFrame.b2 &&
        isCompleteAddCode(input?.text ?? deviceCode)) {
      onPrimary?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final seconds = remaining.inSeconds.clamp(0, 600);
    final copy = _Copy(
      l,
      l.addCodeWorks(
        '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
      ),
    );
    final comparison = (screen, sas);
    if (widget.onPresented != null &&
        _presented != comparison &&
        (screen == AddCodeFrame.b3 ||
            screen == AddCodeFrame.a2 ||
            screen == AddCodeFrame.a2Waiting)) {
      final renderedWidget = widget;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // A replaced/unmounted comparison cannot announce another context's
        // display, and countdown rebuilds cannot emit repeated readiness.
        if (!mounted || !identical(widget, renderedWidget)) return;
        _presented = comparison;
        widget.onPresented!();
      });
    }
    final title = switch (screen) {
      AddCodeFrame.a1 => copy.add,
      AddCodeFrame.bScan => copy.otherDevice,
      AddCodeFrame.bPending => l.addCodeUnknownTitle,
      AddCodeFrame.aUnknown =>
        widget.offerUnavailable ? copy.add : l.addCodeUnknownTitle,
      AddCodeFrame.a2 || AddCodeFrame.a2Waiting => copy.compareTitle,
      AddCodeFrame.b1Empty ||
      AddCodeFrame.b1Filled ||
      AddCodeFrame.b1Error ||
      AddCodeFrame.b2 => copy.enter,
      AddCodeFrame.b3 || AddCodeFrame.b3b => copy.compareTitle,
      _ => null,
    };
    final content = switch (screen) {
      AddCodeFrame.a1 => _showCode(context, copy),
      AddCodeFrame.bScan => _list([
        _card([
          _body(context, l.addCodeScanEntryHelp),
          const SizedBox(height: AppSpacing.l),
          CtaButton(label: l.addCodeScan, onPressed: widget.onScan),
          const SizedBox(height: AppSpacing.m),
          CtaButton(
            label: l.addCodeEnterInstead,
            variant: CtaVariant.secondary,
            onPressed: widget.onEnterCode,
          ),
        ]),
      ]),
      AddCodeFrame.aUnknown => _list([
        _card([
          _body(
            context,
            widget.offerUnavailable
                ? l.e2eManualPairFailed
                : l.addCodeUnknownHelp,
          ),
          const SizedBox(height: AppSpacing.xl),
          CtaButton(label: l.addCodeCheckAgain, onPressed: onPrimary),
          const SizedBox(height: AppSpacing.m),
          CtaButton(
            label: l.close,
            variant: CtaVariant.secondary,
            onPressed: onDone,
          ),
        ]),
      ]),
      AddCodeFrame.a2 || AddCodeFrame.a2Waiting => _list([
        _card([
          _body(context, copy.compareHelp),
          const SizedBox(height: AppSpacing.xl),
          _code(formatAddCodeSas(sas)),
          const SizedBox(height: AppSpacing.xl),
          if (screen == AddCodeFrame.a2Waiting) ...[
            _waiting(context, copy.waitB),
          ] else
            CtaButton(label: copy.match, onPressed: onPrimary),
          const SizedBox(height: AppSpacing.m),
          CtaButton(
            label: copy.mismatch,
            variant: CtaVariant.secondary,
            onPressed: onMismatch,
          ),
          const SizedBox(height: AppSpacing.l),
          _body(context, copy.caution, secondary: true),
        ]),
      ]),
      AddCodeFrame.a3 || AddCodeFrame.a3Cancelled => _list([
        StateCard(
          margin: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          icon: AppIcons.check,
          tone: StateCardTone.ok,
          title:
              widget.automatic && widget.verifiedDeviceName?.isNotEmpty == true
              ? l.addCodeDeviceAddedNamed(widget.verifiedDeviceName!)
              : copy.added,
          subtitle: screen == AddCodeFrame.a3Cancelled
              ? '${copy.addedHelp}\n${l.addCodeAddedBeforeCancel}'
              : copy.addedHelp,
        ),
        const SizedBox(height: AppSpacing.l),
        _gutter(CtaButton(label: copy.done, onPressed: onDone)),
        if (screen == AddCodeFrame.a3Cancelled || widget.automatic) ...[
          const SizedBox(height: AppSpacing.m),
          _gutter(
            CtaButton(
              label: l.addCodeRemoveDevice,
              variant: CtaVariant.secondary,
              onPressed: widget.onRemove,
            ),
          ),
        ],
      ]),
      AddCodeFrame.b0 => _list([
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.server,
              title: copy.server,
              onTap: widget.onServer,
            ),
            SettingsRow(
              icon: AppIcons.devices,
              title: copy.otherDevice,
              subtitle: copy.otherDeviceHelp,
              onTap: onPrimary,
            ),
          ],
        ),
      ]),
      AddCodeFrame.b1Empty ||
      AddCodeFrame.b1Filled ||
      AddCodeFrame.b1Error ||
      AddCodeFrame.b2 => _enterCode(context, copy),
      AddCodeFrame.b3 || AddCodeFrame.b3b => _list([
        _card([
          _body(context, copy.confirmHelp),
          const SizedBox(height: AppSpacing.xl),
          _code(formatAddCodeSas(sas)),
          const SizedBox(height: AppSpacing.xl),
          if (screen == AddCodeFrame.b3b)
            _waiting(context, copy.waiting)
          else ...[
            CtaButton(label: copy.confirmMatch, onPressed: onPrimary),
            const SizedBox(height: AppSpacing.m),
            CtaButton(
              label: copy.mismatch,
              variant: CtaVariant.secondary,
              onPressed: onMismatch,
            ),
          ],
        ]),
      ]),
      AddCodeFrame.b4 ||
      AddCodeFrame.b4Upgrade ||
      AddCodeFrame.aPeerCancelled ||
      AddCodeFrame.aExpired => _list([
        _card([
          _body(context, switch (screen) {
            AddCodeFrame.aPeerCancelled => l.addCodePeerCancelled,
            AddCodeFrame.aExpired => l.addCodeOwnerExpired,
            AddCodeFrame.b4Upgrade => copy.upgrade,
            _ when widget.historyTooLong => l.addCodeHistoryTooLong,
            _ => widget.codeAlreadyUsed ? l.addCodeAlreadyUsed : copy.failed,
          }),
          const SizedBox(height: AppSpacing.xl),
          CtaButton(
            label:
                screen == AddCodeFrame.aPeerCancelled ||
                    screen == AddCodeFrame.aExpired
                ? l.addCodeMakeNewCode
                : copy.newCode,
            onPressed: onNewCode,
          ),
        ]),
      ]),
      AddCodeFrame.bPending => _list([
        _card([
          _waiting(
            context,
            widget.automatic
                ? AppLocalizations.of(context)!.addCodeAddingDevice
                : copy.checking,
          ),
        ]),
      ]),
      AddCodeFrame.bRejected => _list([
        _card([
          _body(context, l.addCodeRejected),
          const SizedBox(height: AppSpacing.xl),
          CtaButton(label: copy.done, onPressed: onDone),
        ]),
      ]),
    };
    if (title == null) {
      return Material(
        type: MaterialType.transparency,
        child: AppCanvas(child: content),
      );
    }
    return SettingsScaffold(
      title: title,
      wrapTitle: true,
      leading: screen == AddCodeFrame.bScan
          ? const BackButton(style: _touchStyle)
          : null,
      child: content,
    );
  }

  Widget _list(List<Widget> children) => ListView(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
    children: children,
  );

  Widget _showCode(BuildContext context, _Copy copy) => CustomScrollView(
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.only(top: AppSpacing.l),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _card([
                if (isCompleteAddCode(deviceCode)) ...[
                  Center(
                    child: Semantics(
                      label: AppLocalizations.of(context)!.addCodeQrLabel,
                      image: true,
                      child: ExcludeSemantics(
                        // Opaque white and a four-module quiet zone are part of
                        // the QR contract, independent of the active theme.
                        child: QrImageView(
                          data: encodeAddCodePayload(deviceCode),
                          size: PlatformUI.isDesktop ? 260 : 220,
                          padding: const EdgeInsets.all(AppSpacing.xxl),
                          backgroundColor: Colors.white,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.l),
                ] else ...[
                  CtaButton(
                    label: AppLocalizations.of(context)!.addCodeCreating,
                    busy: true,
                    shimmer: false,
                  ),
                  const SizedBox(height: AppSpacing.l),
                ],
                Text(
                  copy.yourCode,
                  textAlign: TextAlign.center,
                  style: AppTypography.rowTitle.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.l),
                _deviceCodeDisplay(deviceCode),
                const SizedBox(height: AppSpacing.m),
                Center(
                  child: TextButton.icon(
                    style: _touchStyle,
                    onPressed: onCopy,
                    icon: const Icon(AppIcons.copy),
                    label: Text(copy.copy),
                  ),
                ),
              ]),
              const SizedBox(height: AppSpacing.xl),
              _gutter(_body(context, copy.instructions)),
              const SizedBox(height: AppSpacing.xl),
              _gutter(_waiting(context, copy.waiting, expires: copy.expires)),
            ],
          ),
        ),
      ),
      SliverFillRemaining(
        hasScrollBody: false,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.end,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: AppSpacing.xl),
              CtaButton(
                label: copy.cancel,
                variant: CtaVariant.secondary,
                onPressed: onCancel,
              ),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _enterCode(BuildContext context, _Copy copy) => _list([
    _card([
      LayoutBuilder(
        builder: (context, constraints) {
          final style = _deviceCodeStyle(context, constraints.maxWidth);
          final value = _deviceCodeLines(
            context,
            deviceCode,
            style,
            constraints.maxWidth,
          );
          final hint = _deviceCodeLines(
            context,
            _placeholder,
            style,
            constraints.maxWidth,
          );
          return Semantics(
            label: copy.enter,
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.enter): _submitInput,
                const SingleActivator(LogicalKeyboardKey.numpadEnter):
                    _submitInput,
              },
              child: TextFormField(
                controller: input,
                initialValue: input != null
                    ? null
                    : screen == AddCodeFrame.b1Empty
                    ? ''
                    : value,
                onChanged: onChanged,
                inputFormatters: const [AddCodeInputFormatter()],
                textInputAction: TextInputAction.done,
                onFieldSubmitted: (_) => _submitInput(),
                enabled: screen != AddCodeFrame.b2,
                minLines: hint.split('\n').length,
                maxLines: null,
                style: style,
                textDirection: TextDirection.ltr,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                decoration: InputDecoration(
                  hintText: hint,
                  hintMaxLines: hint.split('\n').length,
                  hintStyle: style.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                  errorText: screen == AddCodeFrame.b1Error ? copy.typo : null,
                  errorMaxLines: 4,
                  constraints: const BoxConstraints(
                    minHeight: AppLayout.hitTarget,
                  ),
                ),
              ),
            ),
          );
        },
      ),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton.icon(
          style: _touchStyle,
          onPressed: screen == AddCodeFrame.b2 ? null : onPaste,
          icon: const Icon(AppIcons.paste),
          label: Text(copy.paste),
        ),
      ),
      const SizedBox(height: AppSpacing.l),
      _body(context, copy.findCode, secondary: true),
      const SizedBox(height: AppSpacing.xl),
      if (screen == AddCodeFrame.b2)
        _waiting(
          context,
          widget.automatic
              ? AppLocalizations.of(context)!.addCodeAddingDevice
              : copy.checking,
        )
      else
        CtaButton(
          label: copy.next,
          onPressed:
              screen != AddCodeFrame.b1Empty &&
                  isCompleteAddCode(input?.text ?? deviceCode)
              ? onPrimary
              : null,
        ),
    ]),
  ]);
}

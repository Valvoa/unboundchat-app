// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/app_chroma.dart';
import '../../../core/config/spacing.dart';
import '../../../core/errors/exceptions.dart';
import '../../../l10n/app_localizations.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../settings/presentation/widgets/settings_scaffold.dart';
import '../application/add_code_input.dart';

const _cameraChannel = MethodChannel('com.marko.unboundchat/device_scanner');

/// Camera exists only on this route. Frames and barcode contents never leave
/// the scanner; diagnostics contain fixed outcome codes only.
class AddCodeScanner extends StatefulWidget {
  const AddCodeScanner({this.controller, super.key});
  final MobileScannerController? controller;

  @override
  State<AddCodeScanner> createState() => _AddCodeScannerState();
}

class _AddCodeScannerState extends State<AddCodeScanner>
    with WidgetsBindingObserver {
  late final _camera =
      widget.controller ??
      MobileScannerController(
        autoStart: false,
        formats: const [BarcodeFormat.qrCode],
        returnImage: false,
      );
  bool _accepted = false, _invalid = false, _permanentlyDenied = false;
  bool _starting = false;
  Object? _error;
  final _watch = Stopwatch()..start();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _log('opened');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_start());
    });
  }

  void _log(String outcome, {Object? error}) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.apiAddCodeTimedOut
          : error != null
          ? LogEvents.apiAddCodeDegraded
          : outcome == 'started'
          ? LogEvents.apiAddCodeStarted
          : outcome == 'accepted'
          ? LogEvents.apiAddCodeOk
          : LogEvents.apiAddCodeObserved,
      fields: {
        'operation': LogValue.token('device_scanner'),
        'state': LogValue.token(outcome),
        'elapsedMs': LogValue.elapsed(_watch.elapsed),
        if (error != null) ...{
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eAddCodeUnavailable),
        },
      },
    );
  }

  Future<void> _action(String operation, Future<void> Function() work) async {
    try {
      await bounded(
        work(),
        within: const Duration(seconds: 15),
        onTimeout: LogEvents.apiAddCodeTimedOut,
        onFailure: LogEvents.apiAddCodeDegraded,
        failureCode: AppErrorCode.e2eAddCodeUnavailable,
      );
      _log(operation);
    } on Object catch (error) {
      _log('${operation}_failed', error: error);
      if (mounted) setState(() => _error = error);
    }
  }

  Future<void> _start() async {
    if (_accepted || !mounted || _starting) return;
    _starting = true;
    _log('started');
    await _action('camera_ready', () async {
      await _camera.start();
      if (_camera.value.error case final error?) {
        // mobile_scanner reports permission errors in its value, not by throw.
        throw error;
      }
      if (mounted) {
        setState(() {
          _error = null;
          _permanentlyDenied = false;
        });
      }
    });
    if (_error case MobileScannerException(
      errorCode: MobileScannerErrorCode.permissionDenied,
    )) {
      _log('permission_denied', error: _error);
      await _action('permission_checked', () async {
        final permanent = await _cameraChannel.invokeMethod<bool>(
          'permanentlyDenied',
        );
        if (mounted) setState(() => _permanentlyDenied = permanent == true);
      });
    }
    _starting = false;
  }

  void _detected(BarcodeCapture capture) {
    if (_accepted || _error != null) return;
    for (final barcode in capture.barcodes) {
      final code = decodeAddCodePayload(barcode.rawValue ?? '');
      if (code == null) continue;
      _accepted = true;
      _log('accepted');
      // Unmounting owns camera shutdown; only the canonical code crosses back
      // to the same submit callback used by the manual Continue action.
      Navigator.of(context).pop(code);
      return;
    }
    if (!_invalid) {
      _log('foreign_or_malformed', error: const FormatException());
      setState(() => _invalid = true);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_start());
    } else if (state == AppLifecycleState.inactive) {
      unawaited(_action('paused', _camera.stop));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _log(_accepted ? 'closed_after_scan' : 'cancelled');
    // The route owns injected controllers too, so tests exercise cleanup.
    unawaited(_action('camera_closed', _camera.dispose));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l.addCodeScanTitle,
      actions: [
        ValueListenableBuilder<MobileScannerState>(
          valueListenable: _camera,
          builder: (context, value, _) =>
              value.torchState == TorchState.unavailable || _error != null
              ? const SizedBox.shrink()
              : IconButton(
                  tooltip: l.addCodeTorch,
                  constraints: const BoxConstraints(
                    minWidth: AppLayout.hitTarget,
                    minHeight: AppLayout.hitTarget,
                  ),
                  isSelected: value.torchState == TorchState.on,
                  onPressed: () =>
                      _action('torch_changed', _camera.toggleTorch),
                  icon: const Icon(Icons.flashlight_on),
                ),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Text(l.addCodeScanHelp),
          ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Keep the controller attached for foreground permission retry.
                Offstage(
                  offstage: _error != null,
                  child: MobileScanner(
                    controller: _camera,
                    onDetect: _detected,
                    onDetectError: (error, _) {
                      _log('capture_failed', error: error);
                      if (mounted) setState(() => _error = error);
                    },
                  ),
                ),
                if (_error == null) const _ScanFrame(),
                if (_error != null)
                  Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.l),
                      child: Text(l.addCodeCameraUnavailable),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_invalid && _error == null) ...[
                  Semantics(liveRegion: true, child: Text(l.addCodeQrInvalid)),
                  const SizedBox(height: AppSpacing.l),
                ],
                if (_permanentlyDenied) ...[
                  CtaButton(
                    label: l.addCodeOpenSettings,
                    onPressed: () => _action('settings_opened', () async {
                      await _cameraChannel.invokeMethod<void>('openSettings');
                    }),
                  ),
                  const SizedBox(height: AppSpacing.m),
                ],
                CtaButton(
                  label: l.addCodeEnterInstead,
                  variant: CtaVariant.secondary,
                  onPressed: () => Navigator.of(context).pop(''),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Static guidance retains the same meaning with reduced motion enabled.
class _ScanFrame extends StatelessWidget {
  const _ScanFrame();

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final side = constraints.biggest.shortestSide * .7;
        return Stack(
          fit: StackFit.expand,
          children: [
            CustomPaint(painter: _ScanMaskPainter(context.chroma.scrim)),
            Center(
              child: SizedBox.square(
                dimension: side,
                child: DecoratedBox(
                  key: const ValueKey('add-code-scan-frame'),
                  decoration: BoxDecoration(
                    borderRadius: AppRadius.rM,
                    border: Border.all(color: context.chroma.accent, width: 2),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    ),
  );
}

class _ScanMaskPainter extends CustomPainter {
  const _ScanMaskPainter(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final frame = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: size.center(Offset.zero),
        width: size.shortestSide * .7,
        height: size.shortestSide * .7,
      ),
      const Radius.circular(AppRadius.m),
    );
    final mask = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRRect(frame);
    canvas.drawPath(mask, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_ScanMaskPainter oldDelegate) =>
      color != oldDelegate.color;
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/locale_provider.dart';
import '../../core/config/spacing.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/typography.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// A widget that catches errors in its child's build/layout/paint phases
/// and displays a user-friendly fallback instead of crashing.
class ErrorBoundary extends StatefulWidget {
  const ErrorBoundary({super.key, required this.child, this.onError});

  final Widget child;

  /// Optional callback when an error is caught.
  final void Function(Object error, StackTrace? stack)? onError;

  @override
  State<ErrorBoundary> createState() => _ErrorBoundaryState();
}

class _ErrorBoundaryState extends State<ErrorBoundary> {
  Object? _error;

  @override
  void initState() {
    super.initState();
    _ErrorBoundaryDispatcher.register(this);
  }

  @override
  void dispose() {
    _ErrorBoundaryDispatcher.unregister(this);
    super.dispose();
  }

  @override
  void didUpdateWidget(ErrorBoundary oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Reset error state when the child widget changes,
    // giving the new child a chance to render.
    if (widget.child != oldWidget.child && _error != null) {
      setState(() {
        _error = null;
      });
    }
  }

  void _handleError(FlutterErrorDetails details) {
    if (_error != null) return;

    // Set the guard before invoking either sink. A callback that causes another
    // framework error must not report the same failed render twice.
    _error = details.exception;
    AppLogger.instance.event(
      LogEvents.uiFrameworkErrorFailed,
      fields: {'source': LogValue.token('error_boundary')},
      error: details.exception,
      stackTrace: details.stack,
      localErrorDetail: false,
    );
    widget.onError?.call(details.exception, details.stack);

    // Framework handlers may run while a descendant is in performRebuild.
    // The scoped ErrorWidget supplies the fallback for that frame; mark this
    // ancestor dirty only after the current rendering phase has unwound.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _error != null) setState(() {});
    });
  }

  void _retry() {
    setState(() {
      _error = null;
    });
  }

  bool _containsErrorOrigin(FlutterErrorDetails details) {
    final collector = details.informationCollector;
    if (collector == null) return false;

    for (final diagnostic in collector()) {
      final origin = diagnostic.value;
      if (origin is RenderObject && _containsRenderObject(origin)) {
        return true;
      }
      if (origin is DebugCreator && _containsElement(origin.element)) {
        return true;
      }
      if (origin is Element && _containsElement(origin)) {
        return true;
      }
    }
    return false;
  }

  bool _containsElement(Element element) {
    final boundaryElement = context as Element;
    if (identical(element, boundaryElement)) return true;

    var found = false;
    element.visitAncestorElements((ancestor) {
      found = identical(ancestor, boundaryElement);
      return !found;
    });
    return found;
  }

  bool _containsRenderObject(RenderObject renderObject) {
    final boundaryRoot = context.findRenderObject();
    RenderObject? current = renderObject;
    while (current != null) {
      if (identical(current, boundaryRoot)) return true;
      current = current.parent;
    }
    return false;
  }

  Widget _buildFallback() => _ErrorFallbackWidget(onRetry: _retry);

  @override
  Widget build(BuildContext context) {
    // Normally installed after main.dart's handler because the State mounts
    // under runApp. Rechecking here also handles a boundary Widget constructed
    // before that handler is assigned.
    _ErrorBoundaryDispatcher.ensureInstalled();

    if (_error != null) {
      return _buildFallback();
    }

    return _ErrorBoundaryScope(boundary: this, child: widget.child);
  }
}

/// Coordinates Flutter's process-wide synchronous rendering error hooks.
///
/// Build failures are scoped when Flutter mounts [_ScopedErrorWidget] in place
/// of the broken descendant. Layout and paint failures do not create an
/// [ErrorWidget], so their diagnostic RenderObject is matched against each
/// mounted boundary's render subtree instead. The previously installed
/// handlers are always called exactly once.
///
/// This intentionally does not catch async errors, callbacks outside Flutter's
/// build/layout/paint pipeline, or failures whose custom Flutter diagnostic
/// omits both an Element and RenderObject origin. Those remain the guarded
/// zone's responsibility.
abstract final class _ErrorBoundaryDispatcher {
  static final Set<_ErrorBoundaryState> _boundaries = {};
  static void Function(FlutterErrorDetails)? _previousErrorHandler;
  static ErrorWidgetBuilder? _previousErrorWidgetBuilder;
  static const void Function(FlutterErrorDetails) _errorHandler =
      _dispatchFrameworkError;
  static const ErrorWidgetBuilder _errorWidgetBuilder = _buildErrorWidget;

  static void register(_ErrorBoundaryState boundary) {
    _boundaries.add(boundary);
    ensureInstalled();
  }

  static void unregister(_ErrorBoundaryState boundary) {
    _boundaries.remove(boundary);
    if (_boundaries.isNotEmpty) return;

    if (identical(FlutterError.onError, _errorHandler)) {
      FlutterError.onError = _previousErrorHandler;
    }
    if (identical(ErrorWidget.builder, _errorWidgetBuilder)) {
      ErrorWidget.builder =
          _previousErrorWidgetBuilder ??
          (details) => ErrorWidget(details.exception);
    }
    _previousErrorHandler = null;
    _previousErrorWidgetBuilder = null;
  }

  static void ensureInstalled() {
    if (!identical(FlutterError.onError, _errorHandler)) {
      _previousErrorHandler = FlutterError.onError;
      FlutterError.onError = _errorHandler;
    }
    if (!identical(ErrorWidget.builder, _errorWidgetBuilder)) {
      _previousErrorWidgetBuilder = ErrorWidget.builder;
      ErrorWidget.builder = _errorWidgetBuilder;
    }
  }

  static void _dispatchFrameworkError(FlutterErrorDetails details) {
    for (final boundary in _boundaries.toList().reversed) {
      if (boundary.mounted && boundary._containsErrorOrigin(details)) {
        boundary._handleError(details);
        break;
      }
    }
    _previousErrorHandler?.call(details);
  }

  static Widget _buildErrorWidget(FlutterErrorDetails details) {
    return _ScopedErrorWidget(
      details: details,
      previousBuilder:
          _previousErrorWidgetBuilder ??
          (details) => ErrorWidget(details.exception),
    );
  }
}

class _ErrorBoundaryScope extends InheritedWidget {
  const _ErrorBoundaryScope({required this.boundary, required super.child});

  final _ErrorBoundaryState boundary;

  static _ErrorBoundaryState? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<_ErrorBoundaryScope>()
        ?.boundary;
  }

  @override
  bool updateShouldNotify(_ErrorBoundaryScope oldWidget) =>
      boundary != oldWidget.boundary;
}

class _ScopedErrorWidget extends StatelessWidget {
  const _ScopedErrorWidget({
    required this.details,
    required this.previousBuilder,
  });

  final FlutterErrorDetails details;
  final ErrorWidgetBuilder previousBuilder;

  @override
  Widget build(BuildContext context) {
    final boundary = _ErrorBoundaryScope.maybeOf(context);
    if (boundary == null) return previousBuilder(details);

    boundary._handleError(details);
    return boundary._buildFallback();
  }
}

/// User-friendly fallback widget shown when an error occurs.
class _ErrorFallbackWidget extends StatelessWidget {
  const _ErrorFallbackWidget({this.onRetry});

  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    // The root boundary can replace MaterialApp, leaving no inherited l10n.
    final hasProviderScope =
        context.findAncestorWidgetOfExactType<ProviderScope>() != null ||
        context.findAncestorWidgetOfExactType<UncontrolledProviderScope>() !=
            null;
    final selectedLocale = hasProviderScope
        ? ProviderScope.containerOf(context).read(localeProvider)
        : null;
    final resolvedLocale = AppLocales.resolvePreferredLocales([
      ?selectedLocale,
      ...WidgetsBinding.instance.platformDispatcher.locales,
    ], AppLocales.supportedLocales);
    final l10n =
        AppLocalizations.of(context) ?? lookupAppLocalizations(resolvedLocale);

    return Directionality(
      textDirection:
          Directionality.maybeOf(context) ??
          (AppLocales.isRtl(resolvedLocale)
              ? TextDirection.rtl
              : TextDirection.ltr),
      child: _buildContent(context, l10n),
    );
  }

  Widget _buildContent(BuildContext context, AppLocalizations l10n) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: context.chroma.dangerContainer,
                borderRadius: AppRadius.rM,
                border: Border.all(
                  color: context.chroma.danger.withValues(alpha: .45),
                ),
              ),
              child: Icon(
                AppIcons.errorOutlineRounded,
                color: context.chroma.danger,
                size: 28,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Text(
              l10n.errorBoundaryTitle,
              style: AppTypography.stubTitleSerif.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              l10n.errorBoundaryDescription,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 14,
                color: context.chroma.textTertiary,
                height: 1.5,
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(height: AppSpacing.l),
              FilledButton(onPressed: onRetry, child: Text(l10n.retry)),
            ],
          ],
        ),
      ),
    );
  }
}

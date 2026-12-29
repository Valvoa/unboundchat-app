// SPDX-License-Identifier: MIT
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/key_field.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/domain/entities/api_key.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../data/providers/self_hosted_connection_provider.dart';
import '../../data/providers/self_hosted_providers.dart';
import '../../domain/models/self_hosted_api_key_edit.dart';
import '../../domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Narrowest room, at normal text size, for "test" and "save" side by side.
/// A 384-point phone leaves 352, enough even for Greek in two lines;
/// a 360-point one leaves 328, too little even for English.
const double _actionRowMinWidth = 350;

/// What "save" always leaves to "test" in that row, at normal text size.
/// Ukrainian is the tightest: 133.2 keeps its label wrapping between words.
const double _testButtonMinWidth = 134;

class EditEndpointScreen extends ConsumerStatefulWidget {
  final SelfHostedEndpoint? endpoint;

  const EditEndpointScreen({super.key, this.endpoint});

  @override
  ConsumerState<EditEndpointScreen> createState() => _EditEndpointScreenState();
}

class _EditEndpointScreenState extends ConsumerState<EditEndpointScreen> {
  final _formKey = GlobalKey<FormState>();
  final _urlFieldKey = GlobalKey<FormFieldState<String>>();
  late final TextEditingController _nameController;
  late final TextEditingController _urlController;
  late final TextEditingController _apiKeyController;
  late String _observedUrlText;
  bool _isTesting = false;
  int _configurationGeneration = 0;
  ConnectionTestResult? _testResult;
  bool _isSaving = false;
  bool _obscureKey = true;
  SelfHostedApiKeyEditMode _apiKeyEditMode = SelfHostedApiKeyEditMode.keep;
  bool? _hasExistingApiKey;
  bool _confirmKeyReuseAcrossOrigins = false;

  bool get _isEditing => widget.endpoint != null;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.endpoint?.name ?? '');
    _urlController = TextEditingController(
      text: widget.endpoint?.baseUrl ?? '',
    );
    _observedUrlText = _urlController.text;
    _urlController.addListener(_onUrlTextChanged);
    _apiKeyController = TextEditingController();
    _hasExistingApiKey = _isEditing ? null : false;
    if (_isEditing) {
      _loadExistingApiKey();
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _urlController.removeListener(_onUrlTextChanged);
    _urlController.dispose();
    _apiKeyController.dispose();
    super.dispose();
  }

  Future<void> _loadExistingApiKey() async {
    String? apiKey;
    try {
      apiKey = await ref
          .read(selfHostedEndpointRepositoryProvider)
          .getApiKey(widget.endpoint!.id);
    } catch (error, stackTrace) {
      // Secure storage failed, so whether a key exists is unknown. Presenting
      // "no key" keeps the screen usable (the user can enter a replacement)
      // and the failure is reported instead of masquerading as no-key.
      AppLogger.instance.event(
        LogEvents.modelSelfHostedEndpointLoadFailed,
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (mounted) {
      setState(() {
        _hasExistingApiKey = apiKey != null && apiKey.isNotEmpty;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: _isEditing
          ? l10n.selfHostedEditEndpoint
          : l10n.selfHostedAddEndpoint,
      child: Form(
        key: _formKey,
        child: ListView(
          padding: EdgeInsets.only(
            bottom: 24 + MediaQuery.of(context).padding.bottom,
          ),
          children: [
            SectionHeader(label: l10n.selfHostedEndpointName),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: _LabeledField(
                controller: _nameController,
                hintText: l10n.selfHostedEndpointNameHint,
                textInputAction: TextInputAction.next,
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return l10n.selfHostedNameRequired;
                  }
                  return null;
                },
              ),
            ),
            SectionHeader(label: l10n.selfHostedBaseUrl),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: FormField<String>(
                key: _urlFieldKey,
                validator: (_) {
                  final value = _urlController.text;
                  if (value.trim().isEmpty) {
                    return l10n.selfHostedUrlRequired;
                  }
                  return _localizedTransportIssue(
                    l10n,
                    SelfHostedEndpoint.validateTransport(
                      value,
                      hasApiKey: _willUseApiKey,
                    ),
                  );
                },
                builder: (field) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      label: l10n.selfHostedBaseUrl,
                      child: KeyField(
                        controller: _urlController,
                        hint: 'http://192.0.2.100:11434/v1',
                        obscure: false,
                        showVisibilityToggle: false,
                        keyboardType: TextInputType.url,
                        textInputAction: TextInputAction.next,
                        state: _isTesting
                            ? KeyFieldState.busy
                            : field.hasError
                            ? KeyFieldState.bad
                            : KeyFieldState.idle,
                        onChanged: (_) {
                          field.reset();
                        },
                      ),
                    ),
                    if (field.errorText case final error?) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          error,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.danger,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                AppSpacing.s,
                AppSpacing.l,
                0,
              ),
              child: Text(
                l10n.selfHostedBaseUrlHelper,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  color: context.chroma.textTertiary,
                  height: 1.4,
                ),
              ),
            ),
            if (Platform.isAndroid)
              _LocalhostWarning(controller: _urlController),
            if (!_isTesting)
              _V1Hint(controller: _urlController, onApply: _applyV1Hint),
            SectionHeader(label: l10n.selfHostedApiKey),
            if (_isEditing)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: FormField<void>(
                  validator: (_) => _validateApiKeyEdit(l10n),
                  builder: (field) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_hasExistingApiKey == null)
                          const Center(child: CircularProgressIndicator())
                        else ...[
                          Text(
                            _hasExistingApiKey!
                                ? l10n.configured
                                : l10n.notConfigured,
                            style: TextStyle(
                              fontFamily: AppTypography.fontFamily,
                              fontSize: 12,
                              color: context.chroma.textTertiary,
                            ),
                          ),
                          RadioGroup<SelfHostedApiKeyEditMode>(
                            groupValue: _apiKeyEditMode,
                            onChanged: (value) {
                              if (value == null) return;
                              setState(() {
                                _configurationGeneration++;
                                _apiKeyEditMode = value;
                                _confirmKeyReuseAcrossOrigins = false;
                                _testResult = null;
                              });
                              field.didChange(null);
                            },
                            child: Column(
                              children: [
                                RadioListTile<SelfHostedApiKeyEditMode>(
                                  value: SelfHostedApiKeyEditMode.keep,
                                  title: Text(l10n.selfHostedKeepApiKey),
                                  contentPadding: EdgeInsets.zero,
                                ),
                                RadioListTile<SelfHostedApiKeyEditMode>(
                                  value: SelfHostedApiKeyEditMode.replace,
                                  title: Text(l10n.selfHostedReplaceApiKey),
                                  contentPadding: EdgeInsets.zero,
                                ),
                                RadioListTile<SelfHostedApiKeyEditMode>(
                                  value: SelfHostedApiKeyEditMode.remove,
                                  title: Text(l10n.selfHostedRemoveApiKey),
                                  contentPadding: EdgeInsets.zero,
                                ),
                              ],
                            ),
                          ),
                          if (_apiKeyEditMode ==
                                  SelfHostedApiKeyEditMode.keep &&
                              _hasExistingApiKey! &&
                              _originChanged)
                            CheckboxListTile(
                              value: _confirmKeyReuseAcrossOrigins,
                              onChanged: (value) {
                                setState(() {
                                  _configurationGeneration++;
                                  _testResult = null;
                                  _confirmKeyReuseAcrossOrigins =
                                      value ?? false;
                                });
                                field.didChange(null);
                              },
                              title: Text(l10n.selfHostedConfirmKeyReuse),
                              contentPadding: EdgeInsets.zero,
                              controlAffinity: ListTileControlAffinity.leading,
                            ),
                        ],
                        if (field.hasError)
                          Text(
                            field.errorText!,
                            style: TextStyle(
                              fontFamily: AppTypography.fontFamily,
                              fontSize: 12,
                              color: context.chroma.danger,
                              height: 1.4,
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            if (!_isEditing ||
                _apiKeyEditMode == SelfHostedApiKeyEditMode.replace)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: _LabeledField(
                  controller: _apiKeyController,
                  onChanged: _clearCredentialDependentState,
                  hintText: l10n.selfHostedApiKeyHint,
                  mono: true,
                  obscureText: _obscureKey,
                  suffix: Interactive(
                    style: InteractiveStyle.icon,
                    onTap: () => setState(() => _obscureKey = !_obscureKey),
                    semanticLabel: _obscureKey
                        ? l10n.showPhrase
                        : l10n.hidePhrase,
                    child: Icon(
                      _obscureKey
                          ? AppIcons.visibility
                          : AppIcons.visibilityOff,
                      size: 18,
                    ),
                  ),
                  textInputAction: TextInputAction.done,
                  validator: (value) => _validateNewApiKey(l10n, value),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                AppSpacing.s,
                AppSpacing.l,
                0,
              ),
              child: Text(
                l10n.selfHostedApiKeyHelper,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  color: context.chroma.textTertiary,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            if (_testResult != null) ...[
              const SizedBox(height: AppSpacing.m),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: _TestResultPanel(result: _testResult!, l10n: l10n),
              ),
            ],
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // Scale a font size, not the width: Android enlarges small
                  // text only and leaves values of 100 and more as they are.
                  // Smaller text keeps the limits; bold Inter is up to 4 % wider.
                  final textScale =
                      math.max(
                        1.0,
                        MediaQuery.textScalerOf(context).scale(15) / 15,
                      ) *
                      (MediaQuery.boldTextOf(context) ? 1.05 : 1.0);
                  final stacked =
                      constraints.maxWidth < _actionRowMinWidth * textScale;
                  final test = _SecondaryButton(
                    icon: AppIcons.wifi,
                    label: _isTesting
                        ? l10n.selfHostedTesting
                        : l10n.selfHostedTestConnection,
                    onTap: _isTesting || _hasExistingApiKey == null
                        ? null
                        : _testConnection,
                    busy: _isTesting,
                    // Room for two lines at any text size.
                    height: 44 * textScale,
                  );
                  final save = CtaButton(
                    label: _isEditing ? l10n.save : l10n.selfHostedAddEndpoint,
                    icon: AppIcons.check,
                    onPressed: _isSaving || _hasExistingApiKey == null
                        ? null
                        : _save,
                    busy: _isSaving,
                    busyLabel: _isEditing
                        ? l10n.save
                        : l10n.selfHostedAddEndpoint,
                  );
                  if (stacked) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        test,
                        const SizedBox(height: AppSpacing.m),
                        save,
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: test),
                      const SizedBox(width: AppSpacing.s),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth:
                              constraints.maxWidth -
                              AppSpacing.s -
                              _testButtonMinWidth * textScale,
                        ),
                        child: save,
                      ),
                    ],
                  );
                },
              ),
            ),
            if (_isEditing) ...[
              const SizedBox(height: AppSpacing.l),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: Interactive(
                  style: InteractiveStyle.row,
                  onTap: _delete,
                  semanticLabel: l10n.selfHostedDeleteEndpoint,
                  child: Row(
                    children: [
                      Icon(
                        AppIcons.deleteOutline,
                        size: 20,
                        color: context.chroma.danger,
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Flexible(
                        child: Text(
                          l10n.selfHostedDeleteEndpoint,
                          style: AppTypography.controlLabel.copyWith(
                            color: context.chroma.danger,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _onUrlTextChanged() {
    final text = _urlController.text;
    if (_observedUrlText == text) return;
    _observedUrlText = text;
    _clearUrlDependentState();
  }

  void _clearUrlDependentState() {
    setState(() {
      _configurationGeneration++;
      _testResult = null;
      _confirmKeyReuseAcrossOrigins = false;
    });
  }

  void _clearCredentialDependentState() {
    setState(() {
      _configurationGeneration++;
      _testResult = null;
    });
  }

  void _applyV1Hint() {
    final normalized = SelfHostedEndpoint.normalizeBaseUrl(
      _urlController.text.trim(),
    );
    _urlController.value = TextEditingValue(
      text: '$normalized/v1',
      selection: TextSelection.collapsed(offset: normalized.length + 3),
    );
    _urlFieldKey.currentState?.reset();
  }

  Future<void> _testConnection() async {
    if (_isTesting ||
        _hasExistingApiKey == null ||
        !_formKey.currentState!.validate()) {
      return;
    }

    final logger = ref.read(appLoggerProvider);
    final generation = _configurationGeneration;
    bool isCurrent() => mounted && generation == _configurationGeneration;
    void reportDiscarded() {
      logger.event(
        LogEvents.uiActionAbandoned,
        fields: {
          'action': LogValue.token('self_hosted_connection_test'),
          'reason': LogValue.token(
            mounted ? 'configuration_changed' : 'disposed',
          ),
        },
      );
    }

    setState(() {
      _isTesting = true;
      _testResult = null;
    });

    try {
      final url = _urlController.text.trim();
      final apiKey = await _apiKeyForConnectionTest();
      // Credential lookup may yield; never dispatch a mixed configuration.
      if (!isCurrent()) {
        reportDiscarded();
        return;
      }
      final result = await ref
          .read(selfHostedConnectionTesterProvider)
          .testConnection(
            baseUrl: SelfHostedEndpoint.normalizeBaseUrl(url),
            apiKey: apiKey,
            endpointId: widget.endpoint?.id ?? 'test',
            endpointName: _nameController.text.trim(),
          );
      if (!isCurrent()) {
        reportDiscarded();
        return;
      }
      setState(() => _testResult = result);
    } catch (error, stackTrace) {
      logger.event(
        LogEvents.modelSelfHostedEndpointTestFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (!isCurrent()) {
        reportDiscarded();
        return;
      }
      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        setState(() {
          _testResult = ConnectionTestResult.failure(
            message: l10n.unknownError,
          );
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isTesting = false);
      }
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;

    final l10n = AppLocalizations.of(context)!;
    final logger = ref.read(appLoggerProvider);
    setState(() => _isSaving = true);

    try {
      final name = _nameController.text.trim();
      final url = _urlController.text.trim();
      final apiKey = _apiKeyController.text;
      final notifier = ref.read(selfHostedEndpointsProvider.notifier);

      if (_isEditing) {
        final updated = widget.endpoint!.copyWith(name: name, baseUrl: url);
        await notifier.updateEndpoint(updated, apiKeyEdit: _apiKeyEdit(apiKey));
      } else {
        await notifier.addEndpoint(
          name: name,
          baseUrl: url,
          apiKey: apiKey.isEmpty ? null : apiKey,
        );
      }

      ref.invalidate(modelsNotifierProvider);
      // The rebuilt catalog starts empty and loads nothing by itself.
      runDetachedAction(
        event: LogEvents.modelCatalogRefreshFailed,
        action: () => ref.read(modelsNotifierProvider.notifier).fetchModels(),
        fields: {'operation': LogValue.token('endpoint_saved')},
      );

      if (mounted) {
        Navigator.pop(context);
      }
    } catch (error, stackTrace) {
      logger.event(
        LogEvents.modelSelfHostedEndpointSaveFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        final message =
            error is LoggableError &&
                error.errorCode == AppErrorCode.providerAuthenticationFailed
            ? l10n.apiKeyRejected
            : l10n.unknownError;
        AppFeedback.error(context, l10n.failedToSave(message));
      }
    } finally {
      if (mounted) {
        setState(() => _isSaving = false);
      }
    }
  }

  Future<void> _delete() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.selfHostedDeleteEndpoint),
        content: Text(
          l10n.selfHostedDeleteEndpointConfirm(widget.endpoint!.name),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: context.chroma.danger),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref
          .read(selfHostedEndpointsProvider.notifier)
          .deleteEndpoint(widget.endpoint!.id);
      if (mounted) Navigator.pop(context);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {'action': LogValue.token('self_hosted_endpoint_delete')},
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.unknownError);
      }
    }
  }

  bool get _originChanged =>
      _isEditing &&
      !SelfHostedEndpoint.hasSameOrigin(
        widget.endpoint!.baseUrl,
        _urlController.text,
      );

  bool get _willUseApiKey {
    if (!_isEditing) return _apiKeyController.text.trim().isNotEmpty;
    return switch (_apiKeyEditMode) {
      SelfHostedApiKeyEditMode.keep => _hasExistingApiKey ?? false,
      SelfHostedApiKeyEditMode.replace =>
        _apiKeyController.text.trim().isNotEmpty,
      SelfHostedApiKeyEditMode.remove => false,
    };
  }

  String? _localizedTransportIssue(
    AppLocalizations l10n,
    SelfHostedTransportIssue? issue,
  ) {
    return switch (issue) {
      null => null,
      SelfHostedTransportIssue.invalidUrl => l10n.selfHostedUrlInvalid,
      SelfHostedTransportIssue.httpsRequiredWithApiKey =>
        l10n.selfHostedHttpsRequiredWithApiKey,
      SelfHostedTransportIssue.httpRequiresLocalAddress =>
        l10n.selfHostedHttpLocalOnly,
    };
  }

  String? _validateApiKeyEdit(AppLocalizations l10n) {
    if (_apiKeyEditMode == SelfHostedApiKeyEditMode.keep &&
        _hasExistingApiKey == true &&
        _originChanged &&
        !_confirmKeyReuseAcrossOrigins) {
      return l10n.selfHostedConfirmKeyReuseRequired;
    }
    return null;
  }

  /// The typed key, checked before any request: the repository refuses a key
  /// an HTTP header cannot carry, and that refusal reads like a server one.
  String? _validateNewApiKey(AppLocalizations l10n, String? value) {
    final key = value ?? '';
    if (_isEditing &&
        _apiKeyEditMode == SelfHostedApiKeyEditMode.replace &&
        key.trim().isEmpty) {
      return l10n.pleaseEnterApiKey;
    }
    if (key.isEmpty || isHeaderSafeApiKey(normalizeApiKeyInput(key))) {
      return null;
    }
    return l10n.apiKeyInvalidCharacters;
  }

  SelfHostedApiKeyEdit _apiKeyEdit(String apiKey) {
    return switch (_apiKeyEditMode) {
      SelfHostedApiKeyEditMode.keep => SelfHostedApiKeyEdit.keep(
        confirmReuseAcrossOrigins: _confirmKeyReuseAcrossOrigins,
      ),
      SelfHostedApiKeyEditMode.replace => SelfHostedApiKeyEdit.replace(apiKey),
      SelfHostedApiKeyEditMode.remove => const SelfHostedApiKeyEdit.remove(),
    };
  }

  Future<String?> _apiKeyForConnectionTest() async {
    if (!_isEditing) {
      final apiKey = _apiKeyController.text;
      return apiKey.isEmpty ? null : apiKey;
    }
    switch (_apiKeyEditMode) {
      case SelfHostedApiKeyEditMode.keep:
        return ref
            .read(selfHostedEndpointRepositoryProvider)
            .getApiKey(widget.endpoint!.id);
      case SelfHostedApiKeyEditMode.replace:
        return _apiKeyController.text;
      case SelfHostedApiKeyEditMode.remove:
        return null;
    }
  }
}

class _LabeledField extends StatefulWidget {
  final TextEditingController controller;
  final String hintText;
  final Widget? suffix;
  final bool obscureText;

  /// Secrets use the key face; names use the regular control face.
  final bool mono;
  final TextInputAction? textInputAction;
  final FormFieldValidator<String>? validator;
  final VoidCallback? onChanged;

  const _LabeledField({
    required this.controller,
    required this.hintText,
    this.suffix,
    this.mono = false,
    this.obscureText = false,
    this.textInputAction,
    this.validator,
    this.onChanged,
  });

  @override
  State<_LabeledField> createState() => _LabeledFieldState();
}

class _LabeledFieldState extends State<_LabeledField> {
  late final FocusNode _focusNode;

  TextStyle get _textStyle =>
      widget.mono ? AppTypography.keyMono : AppTypography.controlValue;
  bool _focused = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    _focusNode.addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (_focused != _focusNode.hasFocus) {
      setState(() => _focused = _focusNode.hasFocus);
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasError = _errorText != null;
    final borderColor = hasError
        ? context.chroma.danger
        : (_focused ? context.chroma.accent : context.chroma.borderSubtle);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedContainer(
          duration: AppMotion.accessible(context, AppMotion.fast),
          decoration: BoxDecoration(
            color: context.chroma.surfaceRaised,
            borderRadius: AppRadius.rS,
            border: Border.all(color: borderColor, width: 1),
          ),
          constraints: const BoxConstraints(
            minHeight: AppLayout.hitTarget + 10,
          ),
          padding: const EdgeInsetsDirectional.fromSTEB(12, 2, 12, 2),
          child: Row(
            children: [
              Expanded(
                child: TextFormField(
                  controller: widget.controller,
                  focusNode: _focusNode,
                  obscureText: widget.obscureText,
                  textInputAction: widget.textInputAction,
                  onChanged: (v) {
                    widget.onChanged?.call();
                    if (_errorText != null) {
                      setState(() => _errorText = null);
                    }
                  },
                  validator: (value) {
                    final error = widget.validator?.call(value);
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted && _errorText != error) {
                        setState(() => _errorText = error);
                      }
                    });
                    return error;
                  },
                  style: _textStyle.copyWith(color: context.chroma.textPrimary),
                  cursorColor: context.chroma.accent,
                  decoration: InputDecoration(
                    isCollapsed: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 12),
                    border: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    filled: false,
                    fillColor: Colors.transparent,
                    errorStyle: const TextStyle(height: 0, fontSize: 0),
                    hintText: widget.hintText,
                    hintStyle: _textStyle.copyWith(
                      color: context.chroma.textDisabled,
                    ),
                  ),
                ),
              ),
              if (widget.suffix != null) ...[
                const SizedBox(width: AppSpacing.xs),
                widget.suffix!,
              ],
            ],
          ),
        ),
        if (hasError)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s),
            child: Text(
              _errorText!,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.danger,
                height: 1.4,
              ),
            ),
          ),
      ],
    );
  }
}

class _SecondaryButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool busy;
  final double height;

  const _SecondaryButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.busy = false,
    required this.height,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.newChat,
      size: Size(double.infinity, height),
      onTap: onTap,
      enabled: onTap != null,
      semanticLabel: label,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (busy)
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: context.chroma.accent,
              ),
            )
          else
            Icon(icon, size: 16),
          const SizedBox(width: AppSpacing.s),
          Flexible(
            child: Text(
              label,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                letterSpacing: -0.135,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TestResultPanel extends StatelessWidget {
  final ConnectionTestResult result;
  final AppLocalizations l10n;

  const _TestResultPanel({required this.result, required this.l10n});

  @override
  Widget build(BuildContext context) {
    final tone = result.isSuccess
        ? context.chroma.success
        : context.chroma.danger;
    final softTone = result.isSuccess
        ? context.chroma.successContainer
        : context.chroma.dangerContainer;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: softTone,
        borderRadius: AppRadius.rM,
        border: Border.all(color: tone.withValues(alpha: 0.45), width: 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            result.isSuccess ? AppIcons.checkCircle : AppIcons.error,
            size: 18,
            color: tone,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              result.isSuccess
                  ? l10n.selfHostedTestSuccess(result.modelCount!)
                  : l10n.selfHostedTestFailed(
                      result.failureCode ==
                              ConnectionTestFailureCode.authentication
                          ? l10n.apiKeyRejected
                          : l10n.unknownError,
                    ),
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.textPrimary,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LocalhostWarning extends StatelessWidget {
  final TextEditingController controller;
  const _LocalhostWarning({required this.controller});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final url = value.text.trim();
        if (url.isEmpty || !SelfHostedEndpoint.isLocalhostUrl(url)) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.s,
            AppSpacing.l,
            0,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(AppIcons.warning, size: 14, color: context.chroma.danger),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  l10n.selfHostedLocalhostWarning,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.danger,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _V1Hint extends StatelessWidget {
  final TextEditingController controller;
  final VoidCallback onApply;
  const _V1Hint({required this.controller, required this.onApply});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final url = value.text.trim();
        if (url.isEmpty || !SelfHostedEndpoint.isMissingV1Path(url)) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.s,
            AppSpacing.l,
            0,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                AppIcons.infoOutlined,
                size: 14,
                color: context.chroma.accent,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: GestureDetector(
                  onTap: onApply,
                  child: Text(
                    l10n.selfHostedV1Hint,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12,
                      color: context.chroma.accent,
                      height: 1.4,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/key_field.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../domain/entities/api_key.dart';
import '../providers/api_key_provider.dart';
import '../widgets/settings_scaffold.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Returns true for a validated save, false for deletion, or null on cancellation.
class ApiKeySetupScreen extends ConsumerStatefulWidget {
  final ApiProvider provider;

  const ApiKeySetupScreen({super.key, required this.provider});

  @override
  ConsumerState<ApiKeySetupScreen> createState() => _ApiKeySetupScreenState();
}

class _ApiKeySetupScreenState extends ConsumerState<ApiKeySetupScreen> {
  final _controller = TextEditingController();
  final _saveButtonKey = GlobalKey();
  bool _isLoading = false;
  String? _errorMessage;
  bool _hasExistingKey = false;
  bool _isUnverified = false;
  int _keyProbeEpoch = 0;

  @override
  void initState() {
    super.initState();
    _checkExistingKey();
  }

  Future<void> _checkExistingKey() async {
    final epoch = ++_keyProbeEpoch;
    final repository = ref.read(apiKeyRepositoryProvider);
    bool isCurrent() =>
        mounted &&
        epoch == _keyProbeEpoch &&
        identical(repository, ref.read(apiKeyRepositoryProvider));
    try {
      final hasKey = await bounded(
        repository.hasApiKey(widget.provider),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.settingsApiKeyProbeDegraded,
      );
      if (!isCurrent()) return;
      final unverified =
          hasKey &&
          await bounded(
            ref.read(apiKeyUnverifiedProvider(widget.provider).future),
            within: InteractionBudgets.storage,
            onTimeout: LogEvents.settingsApiKeyProbeDegraded,
          );
      if (isCurrent()) {
        setState(() {
          _hasExistingKey = hasKey;
          _isUnverified = unverified;
        });
      }
    } catch (error) {
      if (!mounted || !isCurrent()) return;
      final l10n = AppLocalizations.of(context)!;
      AppFeedback.error(
        context,
        l10n.errorCheckingStatus,
        actionLabel: l10n.retry,
        onAction: _checkExistingKey,
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _validateLocal(AppLocalizations l10n) {
    final value = _controller.text.trim();
    if (value.isEmpty) return l10n.pleaseEnterApiKey;
    if (value.length < 10) return l10n.apiKeyTooShort;
    return null;
  }

  Future<void> _saveKey() async {
    final l10n = AppLocalizations.of(context)!;
    final localError = _validateLocal(l10n);
    if (localError != null) {
      setState(() => _errorMessage = localError);
      return;
    }

    // A startup probe must not overwrite the outcome of this user action.
    _keyProbeEpoch++;
    setState(() => _errorMessage = null);

    final notifier = ref.read(apiKeyNotifierProvider.notifier);
    final result = await runGuardedAction<ApiKeyValidationResult>(
      context,
      event: LogEvents.settingsApiKeySaveFailed,
      within: InteractionBudgets.network,
      setBusy: (busy) => setState(() => _isLoading = busy),
      silent: true,
      action: () =>
          notifier.saveAndValidate(widget.provider, _controller.text.trim()),
    );

    if (result == null) {
      if (mounted) {
        setState(() => _errorMessage = l10n.apiKeyValidationFailed);
        AppFeedback.warning(context, l10n.apiKeyValidationFailed);
      }
      return;
    }
    if (!mounted) return;

    switch (result) {
      case ApiKeyValid():
        final target = _saveButtonKey.currentContext;
        if (target != null && target.mounted) {
          PixelFx.burstAt(context, target: target, spec: PixelBurst.keySaved);
        }
        AppFeedback.success(
          context,
          l10n.apiKeySaved(widget.provider.displayName),
        );
        Navigator.pop(context, true);
      case ApiKeyInvalid():
        final providerName = widget.provider.displayName;
        final message = result is ApiKeyCheckRefused
            ? l10n.apiKeyCheckRefused(providerName)
            : l10n.apiKeyRejectedByProvider(providerName);
        setState(() {
          _errorMessage = message;
          if (result is ApiKeyStoredKeyRejected) {
            _hasExistingKey = true;
            _isUnverified = true;
          }
        });
        AppFeedback.warning(context, message);
        if (result is! ApiKeyStoredKeyRejected) await _checkExistingKey();
      case ApiKeyValidationError():
        if (result is! ApiKeyValidationTimedOut ||
            ref.read(apiKeyNotifierProvider).hasError) {
          final message = result is ApiKeyValidationOffline
              ? l10n.noInternetConnection
              : l10n.apiKeyValidationFailed;
          setState(() => _errorMessage = message);
          AppFeedback.warning(context, message);
          return;
        }
        setState(() {
          _hasExistingKey = true;
          _isUnverified = true;
        });
        AppFeedback.warning(context, l10n.apiKeySavedUnverified);
    }
  }

  Future<void> _deleteKey() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.deleteApiKey),
        content: Text(l10n.deleteApiKeyConfirm(widget.provider.displayName)),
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

    final notifier = ref.read(apiKeyNotifierProvider.notifier);
    final deleted = await runGuardedAction<bool>(
      context,
      event: LogEvents.settingsApiKeyDeleteFailed,
      within: InteractionBudgets.storage,
      failureMessage: (l10n) => l10n.unknownError,
      action: () async {
        await notifier.deleteKey(widget.provider);
        final deletionState = ref.read(apiKeyNotifierProvider);
        if (deletionState.hasError) {
          Error.throwWithStackTrace(
            deletionState.error!,
            deletionState.stackTrace ?? StackTrace.current,
          );
        }
        return true;
      },
    );
    if (deleted == null || !mounted) return;

    AppFeedback.success(context, l10n.apiKeyDeleted);
    Navigator.pop(context, false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.apiKeyPageTitle(widget.provider.displayName),
      child: ListView(
        padding: EdgeInsets.only(
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          if (_hasExistingKey) ...[
            const SizedBox(height: AppSpacing.s),
            StateCard(
              icon: _isUnverified ? AppIcons.infoOutline : AppIcons.checkCircle,
              tone: _isUnverified ? StateCardTone.warn : StateCardTone.ok,
              title: _isUnverified
                  ? l10n.apiKeySavedUnverified
                  : l10n.apiKeyConfigured,
              subtitle: l10n.enterNewKeyToReplace,
            ),
            const SizedBox(height: AppSpacing.l),
          ],
          SectionHeader(label: l10n.apiKeyLabel),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: AppSpacing.l,
            ),
            child: KeyField(
              controller: _controller,
              hint: l10n.enterApiKeyHint(widget.provider.displayName),
              state: _isLoading
                  ? KeyFieldState.busy
                  : _errorMessage != null
                  ? KeyFieldState.bad
                  : KeyFieldState.idle,
              onSubmitted: _isLoading ? null : (_) => _saveKey(),
            ),
          ),
          if (_errorMessage != null)
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                AppSpacing.l,
                AppSpacing.s,
                AppSpacing.l,
                0,
              ),
              child: Text(
                _errorMessage!,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  color: context.chroma.danger,
                  height: 1.4,
                ),
              ),
            ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: AppSpacing.l,
            ),
            child: _ProviderHint(provider: widget.provider, l10n: l10n),
          ),
          const SizedBox(height: AppSpacing.xl),
          Padding(
            padding: const EdgeInsetsDirectional.symmetric(
              horizontal: AppSpacing.l,
            ),
            child: CtaButton(
              key: _saveButtonKey,
              label: l10n.saveAndValidate,
              busy: _isLoading,
              onPressed: _saveKey,
            ),
          ),
          if (_hasExistingKey) ...[
            const SizedBox(height: AppSpacing.l),
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: AppSpacing.l,
              ),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: _deleteKey,
                  icon: const Icon(AppIcons.deleteOutline),
                  label: Text(l10n.delete),
                  style: TextButton.styleFrom(
                    foregroundColor: context.chroma.danger,
                    minimumSize: const Size(44, 44),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ProviderHint extends StatelessWidget {
  final ApiProvider provider;
  final AppLocalizations l10n;

  const _ProviderHint({required this.provider, required this.l10n});

  @override
  Widget build(BuildContext context) {
    String providerName;
    String url;

    switch (provider) {
      case ApiProvider.openRouter:
        providerName = 'OpenRouter';
        url = 'openrouter.ai/keys';
      case ApiProvider.openAi:
        providerName = 'OpenAI';
        url = 'platform.openai.com/api-keys';
      case ApiProvider.google:
        providerName = 'Google AI Studio';
        url = 'aistudio.google.com/apikey';
    }

    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: context.chroma.accentContainer,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: context.chroma.accentBorder, width: 1),
            ),
            alignment: Alignment.center,
            child: Icon(
              AppIcons.infoOutline,
              size: 16,
              color: context.chroma.accent,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.getApiKeyFrom(providerName),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textSecondary,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  url,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: context.chroma.accent,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

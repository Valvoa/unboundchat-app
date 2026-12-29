// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../data/providers/password_recovery_provider.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_text_field.dart';

/// A proved recovery session's existing account form, without a callback route.
class PasswordRecoveryScreen extends ConsumerStatefulWidget {
  const PasswordRecoveryScreen({super.key});
  @override
  ConsumerState<PasswordRecoveryScreen> createState() =>
      _PasswordRecoveryScreenState();
}

class _PasswordRecoveryScreenState
    extends ConsumerState<PasswordRecoveryScreen> {
  final _form = GlobalKey<FormState>();
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  bool _hidden = true;
  var _secretRevision = 0;

  @override
  void dispose() {
    // No secret text belongs in provider state, routes or saved drafts.
    _password.clear();
    _confirmation.clear();
    _password.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    ref.listen(passwordRecoveryAuthorityProvider, (previous, next) {
      if (!identical(previous, next)) {
        _clearSecretFields();
      }
    });
    ref.listen(passwordRecoveryControllerProvider, (previous, next) {
      if (previous?.available == true && !next.available) {
        _clearSecretFields();
      }
    });
    final state = ref.watch(passwordRecoveryControllerProvider);
    final color = context.chroma;
    final error = state.result == PasswordRecoveryResult.samePassword
        ? l10n.passwordRecoverySamePassword
        : !state.available || state.result == PasswordRecoveryResult.unavailable
        ? l10n.passwordRecoveryUnavailable
        : state.result == PasswordRecoveryResult.failed
        ? l10n.passwordRecoveryUpdateFailed
        : null;
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !state.busy) {
          ref.read(passwordRecoveryControllerProvider.notifier).dismiss();
        }
      },
      child: SettingsScaffold(
        title: l10n.passwordRecoveryTitle,
        leading: IconButton(
          tooltip: l10n.close,
          icon: const Icon(AppIcons.close),
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          onPressed: state.busy
              ? null
              : () => ref
                    .read(passwordRecoveryControllerProvider.notifier)
                    .dismiss(),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: FocusTraversalGroup(
            policy: OrderedTraversalPolicy(),
            child: Form(
              key: _form,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    l10n.passwordRecoveryBody,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: color.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.l),
                  if (error != null) ...[
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        error,
                        style: AppTypography.stubBody.copyWith(
                          color: color.danger,
                        ),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.l),
                  ],
                  SectionHeader(label: l10n.enterNewPassword),
                  FocusTraversalOrder(
                    order: const NumericFocusOrder(1),
                    child: Semantics(
                      label: l10n.password,
                      child: SettingsTextField(
                        key: const ValueKey('passwordRecovery.password'),
                        controller: _password,
                        hintText: l10n.password,
                        enabled: state.available && !state.busy,
                        secretInput: true,
                        obscureText: _hidden,
                        textInputAction: TextInputAction.next,
                        prefixIcon: AppIcons.lockOutline,
                        suffix: SizedBox(
                          width: 44,
                          height: 44,
                          child: FocusTraversalOrder(
                            order: const NumericFocusOrder(3),
                            child: Interactive(
                              style: InteractiveStyle.icon,
                              semanticLabel: _hidden
                                  ? l10n.showPassword
                                  : l10n.hidePassword,
                              onTap: state.available && !state.busy
                                  ? () => setState(() => _hidden = !_hidden)
                                  : null,
                              child: Icon(
                                _hidden
                                    ? AppIcons.visibilityOutlined
                                    : AppIcons.visibilityOffOutlined,
                              ),
                            ),
                          ),
                        ),
                        validator: (value) => value == null || value.isEmpty
                            ? l10n.passwordRequired
                            : value.length < 8
                            ? l10n.passwordTooShort
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.l),
                  SectionHeader(label: l10n.confirmPassword),
                  FocusTraversalOrder(
                    order: const NumericFocusOrder(2),
                    child: Semantics(
                      label: l10n.confirmPassword,
                      child: SettingsTextField(
                        key: const ValueKey('passwordRecovery.confirmation'),
                        controller: _confirmation,
                        hintText: l10n.confirmPassword,
                        enabled: state.available && !state.busy,
                        secretInput: true,
                        obscureText: _hidden,
                        prefixIcon: AppIcons.lockOutline,
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => _submit(),
                        validator: (value) => value != _password.text
                            ? l10n.passwordsDoNotMatch
                            : null,
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  CtaButton(
                    label: l10n.save,
                    busy: state.busy,
                    onPressedAsync: state.available && !state.busy
                        ? _submit
                        : null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _clearSecretFields() {
    _secretRevision++;
    _password.clear();
    _confirmation.clear();
    _hidden = true;
  }

  Future<void> _submit() async {
    final state = ref.read(passwordRecoveryControllerProvider);
    if (state.busy ||
        !state.available ||
        !(_form.currentState?.validate() ?? false)) {
      return;
    }
    final authority = ref.read(passwordRecoveryAuthorityProvider);
    final revision = _secretRevision;
    final outcome = await ref
        .read(passwordRecoveryControllerProvider.notifier)
        .submit(_password.text);
    if (!mounted ||
        revision != _secretRevision ||
        !identical(authority, ref.read(passwordRecoveryAuthorityProvider))) {
      return;
    }
    if (outcome == PasswordRecoveryResult.success) {
      _clearSecretFields();
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.passwordChanged,
      );
    }
  }
}

// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/providers/chatgpt_subscription_provider.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/big_code.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../widgets/settings_scaffold.dart';

/// Connects this local workspace to a user's ChatGPT Codex subscription.
class ChatGptSubscriptionScreen extends ConsumerStatefulWidget {
  const ChatGptSubscriptionScreen({super.key});

  @override
  ConsumerState<ChatGptSubscriptionScreen> createState() =>
      _ChatGptSubscriptionScreenState();
}

class _ChatGptSubscriptionScreenState
    extends ConsumerState<ChatGptSubscriptionScreen> {
  late final ChatGptSubscriptionController _controller;
  ChatGptLoginChallenge? _challenge;
  bool _busy = false;
  bool _connected = false;
  bool _failed = false;
  bool _signOutFailure = false;
  int _loginGeneration = 0;

  @override
  void initState() {
    super.initState();
    _controller = ref.read(chatGptSubscriptionControllerProvider);
    _checkStatus();
  }

  Future<void> _checkStatus() async {
    try {
      final connected = await _controller.isConnected();
      if (mounted) setState(() => _connected = connected);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.authChatGptOperationFailed,
        fields: {
          'phase': LogValue.token('status'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _beginLogin() async {
    final generation = ++_loginGeneration;
    setState(() {
      _busy = true;
      _failed = false;
      _signOutFailure = false;
    });
    try {
      final challenge = await _controller.beginLogin();
      if (!mounted || generation != _loginGeneration) return;
      setState(() => _challenge = challenge);
      await launchUrl(
        challenge.verificationUri,
        mode: LaunchMode.externalApplication,
      );
      await _controller.finishLogin();
      if (!mounted || generation != _loginGeneration) {
        return;
      }
      setState(() {
        _connected = true;
        _challenge = null;
      });
    } catch (error) {
      if (!mounted || generation != _loginGeneration) return;
      AppLogger.instance.event(
        LogEvents.authChatGptOperationFailed,
        fields: {
          ...asyncReadFailureFields(error),
          'phase': LogValue.token('sign_in'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      setState(() {
        _failed = true;
        _challenge = null;
      });
    } finally {
      if (mounted && generation == _loginGeneration) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _signOut() async {
    setState(() {
      _busy = true;
      _failed = false;
      _signOutFailure = false;
    });
    try {
      await _controller.signOut();
      if (!mounted) return;
      setState(() {
        _connected = false;
        _challenge = null;
      });
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.authChatGptOperationFailed,
        fields: {
          'phase': LogValue.token('sign_out'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      if (mounted) {
        setState(() {
          _failed = true;
          _signOutFailure = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _loginGeneration++;
    _controller.cancelLogin();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.chatGptSubscriptionTitle,
      child: ListView(
        padding: const EdgeInsetsDirectional.only(bottom: AppSpacing.xxl),
        children: [
          StateCard(
            icon: _connected ? AppIcons.checkCircle : AppIcons.autoAwesome,
            tone: _connected ? StateCardTone.ok : StateCardTone.acc,
            title: _connected ? l10n.connected : l10n.chatGptSubscriptionTitle,
            subtitle: l10n.chatGptSubscriptionDetail,
          ),
          const SizedBox(height: AppSpacing.m),
          if (_connected) ...[
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: AppSpacing.l,
              ),
              child: CtaButton(
                label: l10n.signOut,
                variant: CtaVariant.secondary,
                onPressed: _busy ? null : _signOut,
              ),
            ),
          ] else ...[
            if (_challenge != null) ...[
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: AppSpacing.l,
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.chroma.surface,
                    borderRadius: AppRadius.rM,
                    border: Border.all(color: context.chroma.borderSubtle),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.chatGptDevicePrompt,
                          style: AppTypography.stubBody.copyWith(
                            color: context.chroma.textSecondary,
                          ),
                        ),
                        TextButton(
                          onPressed: () => launchUrl(
                            _challenge!.verificationUri,
                            mode: LaunchMode.externalApplication,
                          ),
                          child: Text(_challenge!.verificationUri.toString()),
                        ),
                        BigCode(code: _challenge!.userCode),
                        const SizedBox(height: AppSpacing.s),
                        Row(
                          children: [
                            TextButton.icon(
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: _challenge!.userCode),
                                );
                                if (context.mounted) {
                                  AppFeedback.success(
                                    context,
                                    l10n.copiedToClipboard,
                                  );
                                }
                              },
                              icon: const Icon(AppIcons.copy),
                              label: Text(l10n.copy),
                            ),
                            const Spacer(),
                            const PixelHopIndicator(),
                            const SizedBox(width: AppSpacing.s),
                            Flexible(
                              child: Text(
                                l10n.chatGptWaiting,
                                style: AppTypography.supporting.copyWith(
                                  color: context.chroma.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                        TextButton(
                          onPressed: () {
                            _loginGeneration++;
                            _controller.cancelLogin();
                            setState(() {
                              _challenge = null;
                              _busy = false;
                            });
                          },
                          child: Text(l10n.cancel),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ] else
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: AppSpacing.l,
                ),
                child: CtaButton(
                  label: l10n.signIn,
                  busy: _busy,
                  onPressed: _busy ? null : _beginLogin,
                ),
              ),
          ],
          if (_failed) ...[
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: AppSpacing.l,
              ),
              child: Text(
                _signOutFailure ? l10n.failed : l10n.signInFailed,
                style: AppTypography.stubBody.copyWith(
                  color: context.chroma.danger,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

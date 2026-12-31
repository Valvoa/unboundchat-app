// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/backup/backup_models.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../data/providers/settings_backup_controller.dart';
import '../widgets/settings_text_field.dart';
import '../widgets/settings_toggle_row.dart';

class S3ConfigResult {
  const S3ConfigResult({
    required this.config,
    required this.credentials,
    required this.preserveExistingCredentials,
  });

  final S3BackupConfig config;
  final S3BackupCredentials credentials;
  final bool preserveExistingCredentials;
}

class NetworkShareConfigResult {
  const NetworkShareConfigResult({
    required this.config,
    required this.credentials,
    required this.preserveExistingCredentials,
  });

  final NetworkShareBackupConfig config;
  final NetworkShareCredentials credentials;
  final bool preserveExistingCredentials;
}

class S3ConfigDialog extends ConsumerStatefulWidget {
  const S3ConfigDialog({super.key, this.initial});

  final S3BackupConfig? initial;

  @override
  ConsumerState<S3ConfigDialog> createState() => _S3ConfigDialogState();
}

class _S3ConfigDialogState extends ConsumerState<S3ConfigDialog> {
  static const _defaultPrefix = 'UnboundChat Backups';

  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _displayName;
  late final TextEditingController _accountId;
  late final TextEditingController _endpoint;
  late final TextEditingController _region;
  late final TextEditingController _bucket;
  late final TextEditingController _prefix;
  late final TextEditingController _accessKeyId;
  late final TextEditingController _secretAccessKey;
  late final TextEditingController _sessionToken;
  late S3BackupPreset _preset;
  late bool _replaceCredentials;
  late bool _pathStyle;
  late bool _allowInsecureHttp;
  bool _advanced = false;
  bool _obscureSecret = true;
  bool _testing = false;
  AuthResult? _testResult;

  bool get _isEditing => widget.initial != null;
  bool get _showCredentialFields => !_isEditing || _replaceCredentials;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _preset = initial?.providerPreset ?? S3BackupPreset.other;
    _displayName = TextEditingController(text: initial?.displayName ?? '');
    _accountId = TextEditingController(
      text: _accountIdFromEndpoint(initial?.endpoint ?? ''),
    );
    _endpoint = TextEditingController(text: initial?.endpoint ?? '');
    _region = TextEditingController(
      text: initial?.region ?? _defaultRegionForPreset(_preset),
    );
    _bucket = TextEditingController(text: initial?.bucket ?? '');
    _prefix = TextEditingController(text: initial?.prefix ?? _defaultPrefix);
    _accessKeyId = TextEditingController();
    _secretAccessKey = TextEditingController();
    _sessionToken = TextEditingController();
    _replaceCredentials = initial == null;
    _pathStyle = initial?.pathStyle ?? _defaultPathStyleForPreset(_preset);
    _allowInsecureHttp = initial?.allowInsecureHttp ?? false;
  }

  @override
  void dispose() {
    _displayName.dispose();
    _accountId.dispose();
    _endpoint.dispose();
    _region.dispose();
    _bucket.dispose();
    _prefix.dispose();
    _accessKeyId.dispose();
    _secretAccessKey.dispose();
    _sessionToken.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return _RemoteConfigShell(
      title: _isEditing
          ? l10n.editS3BackupDestination
          : l10n.addS3BackupDestination,
      subtitle: l10n.s3SetupIntro,
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _FieldGroupLabel(
              label: l10n.s3ProviderPreset,
              help: l10n.s3ProviderPresetHelp,
            ),
            _S3PresetPicker(selected: _preset, onChanged: _changePreset),
            const SizedBox(height: AppSpacing.m),
            _GuidedField(
              controller: _displayName,
              label: l10n.backupDestinationName,
              hintText: _presetLabel(l10n, _preset),
              help: l10n.backupDestinationNameHelp,
              prefixIcon: AppIcons.label,
            ),
            if (_preset == S3BackupPreset.cloudflareR2)
              _GuidedField(
                controller: _accountId,
                label: l10n.s3AccountId,
                hintText: '0123456789abcdef0123456789abcdef',
                help: l10n.s3AccountIdHelp,
                prefixIcon: AppIcons.cloud,
                requiredMessage: l10n.s3AccountId,
                onChanged: (_) => _clearTestResult(),
              ),
            if (_preset == S3BackupPreset.amazonS3)
              _GuidedField(
                controller: _region,
                label: l10n.s3Region,
                hintText: 'us-east-1',
                help: l10n.s3RegionHelp,
                prefixIcon: AppIcons.cloud,
                requiredMessage: l10n.s3Region,
                onChanged: (_) => _clearTestResult(),
              ),
            if (_preset == S3BackupPreset.backblazeB2)
              _GuidedField(
                controller: _endpoint,
                label: l10n.s3BackblazeEndpoint,
                hintText: 'https://s3.us-west-004.backblazeb2.com',
                help: l10n.s3BackblazeEndpointHelp,
                prefixIcon: AppIcons.link,
                requiredMessage: l10n.s3BackblazeEndpoint,
                validator: _validateBackblazeEndpoint,
                onChanged: (_) => _clearTestResult(),
              ),
            if (_preset == S3BackupPreset.other) ...[
              _GuidedField(
                controller: _endpoint,
                label: l10n.s3Endpoint,
                hintText: 'https://s3.example.com',
                help: l10n.s3EndpointHelp,
                prefixIcon: AppIcons.link,
                requiredMessage: l10n.s3Endpoint,
                onChanged: (_) => _clearTestResult(),
              ),
              _GuidedField(
                controller: _region,
                label: l10n.s3Region,
                hintText: 'us-east-1',
                help: l10n.s3RegionHelp,
                prefixIcon: AppIcons.cloud,
                requiredMessage: l10n.s3Region,
                onChanged: (_) => _clearTestResult(),
              ),
            ],
            _GuidedField(
              controller: _bucket,
              label: l10n.s3Bucket,
              hintText: l10n.s3Bucket,
              help: l10n.s3BucketHelp,
              prefixIcon: AppIcons.folder,
              requiredMessage: l10n.s3Bucket,
              onChanged: (_) => _clearTestResult(),
            ),
            if (_showCredentialFields) ...[
              _GuidedField(
                controller: _accessKeyId,
                label: l10n.s3AccessKeyId,
                hintText: l10n.s3AccessKeyId,
                help: l10n.s3AccessKeyIdHelp,
                prefixIcon: AppIcons.key,
                requiredMessage: l10n.s3AccessKeyId,
                onChanged: (_) => _clearTestResult(),
              ),
              _GuidedField(
                controller: _secretAccessKey,
                label: l10n.s3SecretAccessKey,
                hintText: l10n.s3SecretAccessKey,
                help: l10n.s3SecretAccessKeyHelp,
                prefixIcon: AppIcons.key,
                obscure: _obscureSecret,
                requiredMessage: l10n.s3SecretAccessKey,
                onChanged: (_) => _clearTestResult(),
                suffix: _VisibilityToggle(
                  obscure: _obscureSecret,
                  onTap: () => setState(() {
                    _obscureSecret = !_obscureSecret;
                  }),
                ),
              ),
            ] else
              _CredentialsSavedPanel(
                onReplace: () => setState(() {
                  _replaceCredentials = true;
                  _testResult = null;
                }),
              ),
            _AdvancedSection(
              expanded: _advanced,
              onChanged: (value) => setState(() => _advanced = value),
              children: [
                _GuidedField(
                  controller: _prefix,
                  label: l10n.s3Prefix,
                  hintText: _defaultPrefix,
                  help: l10n.s3PrefixHelp,
                  prefixIcon: AppIcons.folder,
                ),
                if (_showCredentialFields)
                  _GuidedField(
                    controller: _sessionToken,
                    label: l10n.s3SessionToken,
                    hintText: l10n.s3SessionToken,
                    help: l10n.s3SessionTokenHelp,
                    prefixIcon: AppIcons.key,
                    onChanged: (_) => _clearTestResult(),
                  ),
                _HelpedToggle(
                  icon: AppIcons.folder,
                  title: l10n.s3PathStyle,
                  help: l10n.s3PathStyleHelp,
                  value: _pathStyle,
                  onChanged: (value) => setState(() {
                    _pathStyle = value;
                    _testResult = null;
                  }),
                ),
                _HelpedToggle(
                  icon: AppIcons.warning,
                  title: l10n.s3AllowInsecureHttp,
                  help: l10n.s3AllowInsecureHttpHelp,
                  value: _allowInsecureHttp,
                  onChanged: (value) => setState(() {
                    _allowInsecureHttp = value;
                    _testResult = null;
                  }),
                ),
              ],
            ),
            if (_testResult != null) ...[
              const SizedBox(height: AppSpacing.s),
              _ConnectionTestPanel(result: _testResult!),
            ],
            const SizedBox(height: AppSpacing.m),
            _DialogActions(
              testing: _testing,
              onTest: _testing
                  ? null
                  : () => _testConnection(popOnSuccess: false),
              onSave: _testing
                  ? null
                  : () => _testConnection(popOnSuccess: true),
            ),
          ],
        ),
      ),
    );
  }

  void _changePreset(S3BackupPreset preset) {
    setState(() {
      _preset = preset;
      _testResult = null;
      _pathStyle = _defaultPathStyleForPreset(preset);
      _allowInsecureHttp = false;
      final defaultRegion = _defaultRegionForPreset(preset);
      if (defaultRegion.isNotEmpty) _region.text = defaultRegion;
    });
  }

  void _clearTestResult() {
    if (_testResult != null) setState(() => _testResult = null);
  }

  Future<void> _testConnection({required bool popOnSuccess}) async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final result = await ref
        .read(settingsBackupControllerProvider)
        .testS3Config(
          config: _buildConfig(),
          credentials: _buildCredentials(),
          preserveExistingCredentials: !_showCredentialFields,
        );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = result;
    });
    if (result.success && popOnSuccess) {
      Navigator.of(context).pop(
        S3ConfigResult(
          config: _buildConfig(),
          credentials: _buildCredentials(),
          preserveExistingCredentials: !_showCredentialFields,
        ),
      );
    }
  }

  S3BackupConfig _buildConfig() {
    final displayName = _displayName.text.trim().isEmpty
        ? null
        : _displayName.text.trim();
    return switch (_preset) {
      S3BackupPreset.cloudflareR2 => S3BackupConfig.cloudflareR2(
        accountId: _accountId.text,
        bucket: _bucket.text,
        displayName: displayName,
        prefix: _prefix.text,
        pathStyle: _pathStyle,
        allowInsecureHttp: _allowInsecureHttp,
      ),
      S3BackupPreset.amazonS3 => S3BackupConfig.amazonS3(
        region: _region.text,
        bucket: _bucket.text,
        displayName: displayName,
        prefix: _prefix.text,
        pathStyle: _pathStyle,
        allowInsecureHttp: _allowInsecureHttp,
      ),
      S3BackupPreset.backblazeB2 => S3BackupConfig.backblazeB2(
        endpoint: _endpoint.text,
        bucket: _bucket.text,
        displayName: displayName,
        prefix: _prefix.text,
        pathStyle: _pathStyle,
        allowInsecureHttp: _allowInsecureHttp,
      ),
      S3BackupPreset.other => S3BackupConfig(
        displayName: displayName,
        endpoint: _endpoint.text,
        region: _region.text,
        bucket: _bucket.text,
        prefix: _prefix.text,
        pathStyle: _pathStyle,
        allowInsecureHttp: _allowInsecureHttp,
      ),
    };
  }

  S3BackupCredentials _buildCredentials() {
    if (!_showCredentialFields) {
      return const S3BackupCredentials(accessKeyId: '', secretAccessKey: '');
    }
    return S3BackupCredentials(
      accessKeyId: _accessKeyId.text,
      secretAccessKey: _secretAccessKey.text,
      sessionToken: _sessionToken.text,
    );
  }

  String? _validateBackblazeEndpoint(String? value) {
    if (value == null || value.trim().isEmpty) {
      return AppLocalizations.of(context)!.s3BackblazeEndpoint;
    }
    if (inferBackblazeB2Region(value).isEmpty) {
      return AppLocalizations.of(context)!.s3BackblazeEndpointInvalid;
    }
    return null;
  }

  String _accountIdFromEndpoint(String endpoint) {
    final uri = Uri.tryParse(
      endpoint.contains('://') ? endpoint : 'https://$endpoint',
    );
    final host = uri?.host.toLowerCase() ?? '';
    const suffix = '.r2.cloudflarestorage.com';
    if (!host.endsWith(suffix)) return '';
    return host.substring(0, host.length - suffix.length);
  }

  String _defaultRegionForPreset(S3BackupPreset preset) => switch (preset) {
    S3BackupPreset.cloudflareR2 => 'auto',
    S3BackupPreset.amazonS3 => 'us-east-1',
    S3BackupPreset.backblazeB2 => '',
    S3BackupPreset.other => 'us-east-1',
  };

  bool _defaultPathStyleForPreset(S3BackupPreset preset) =>
      preset != S3BackupPreset.amazonS3;
}

class NetworkShareConfigDialog extends ConsumerStatefulWidget {
  const NetworkShareConfigDialog({super.key, this.initial});

  final NetworkShareBackupConfig? initial;

  @override
  ConsumerState<NetworkShareConfigDialog> createState() =>
      _NetworkShareConfigDialogState();
}

class _NetworkShareConfigDialogState
    extends ConsumerState<NetworkShareConfigDialog> {
  static const _defaultRemotePath = 'UnboundChat Backups';

  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _displayName;
  late final TextEditingController _address;
  late final TextEditingController _host;
  late final TextEditingController _share;
  late final TextEditingController _remotePath;
  late final TextEditingController _domain;
  late final TextEditingController _username;
  late final TextEditingController _password;
  bool _advanced = false;
  late bool _replaceCredentials;
  late bool _requireSigning;
  late bool _requireEncryption;
  bool _obscurePassword = true;
  bool _testing = false;
  AuthResult? _testResult;

  bool get _isEditing => widget.initial != null;
  bool get _showCredentialFields => !_isEditing || _replaceCredentials;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _displayName = TextEditingController(text: initial?.displayName ?? '');
    _address = TextEditingController(
      text: initial == null ? '' : _addressFromConfig(initial),
    );
    _host = TextEditingController(text: initial?.host ?? '');
    _share = TextEditingController(text: initial?.share ?? '');
    _remotePath = TextEditingController(
      text: initial?.remotePath ?? _defaultRemotePath,
    );
    _domain = TextEditingController();
    _username = TextEditingController();
    _password = TextEditingController();
    _replaceCredentials = initial == null;
    _requireSigning = initial?.requireSigning ?? true;
    _requireEncryption = initial?.requireEncryption ?? false;
  }

  @override
  void dispose() {
    _displayName.dispose();
    _address.dispose();
    _host.dispose();
    _share.dispose();
    _remotePath.dispose();
    _domain.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return _RemoteConfigShell(
      title: _isEditing
          ? l10n.editNetworkShareBackupDestination
          : l10n.addNetworkShareBackupDestination,
      subtitle: l10n.networkShareSetupIntro,
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _GuidedField(
              controller: _displayName,
              label: l10n.backupDestinationName,
              hintText: l10n.networkShare,
              help: l10n.backupDestinationNameHelp,
              prefixIcon: AppIcons.label,
            ),
            _GuidedField(
              controller: _address,
              label: l10n.networkShareAddress,
              hintText: r'\\server\share\UnboundChat Backups',
              help: l10n.networkShareAddressHelp,
              prefixIcon: AppIcons.folder,
              requiredMessage: l10n.networkShareAddress,
              validator: _validateNetworkAddress,
              onChanged: (_) => _clearTestResult(),
            ),
            if (_showCredentialFields) ...[
              _GuidedField(
                controller: _username,
                label: l10n.networkShareUsername,
                hintText: l10n.networkShareUsername,
                help: l10n.networkShareUsernameHelp,
                prefixIcon: AppIcons.key,
                onChanged: (_) => _clearTestResult(),
              ),
              _GuidedField(
                controller: _password,
                label: l10n.networkSharePassword,
                hintText: l10n.networkSharePassword,
                help: l10n.networkSharePasswordHelp,
                prefixIcon: AppIcons.key,
                obscure: _obscurePassword,
                onChanged: (_) => _clearTestResult(),
                suffix: _VisibilityToggle(
                  obscure: _obscurePassword,
                  onTap: () => setState(() {
                    _obscurePassword = !_obscurePassword;
                  }),
                ),
              ),
            ] else
              _CredentialsSavedPanel(
                onReplace: () => setState(() {
                  _replaceCredentials = true;
                  _testResult = null;
                }),
              ),
            _AdvancedSection(
              expanded: _advanced,
              onChanged: _setAdvanced,
              children: [
                _GuidedField(
                  controller: _host,
                  label: l10n.networkShareHost,
                  hintText: 'server',
                  help: l10n.networkShareHostHelp,
                  prefixIcon: AppIcons.link,
                  requiredMessage: _advanced ? l10n.networkShareHost : null,
                  onChanged: (_) => _clearTestResult(),
                ),
                _GuidedField(
                  controller: _share,
                  label: l10n.networkShareName,
                  hintText: 'share',
                  help: l10n.networkShareNameHelp,
                  prefixIcon: AppIcons.folder,
                  requiredMessage: _advanced ? l10n.networkShareName : null,
                  onChanged: (_) => _clearTestResult(),
                ),
                _GuidedField(
                  controller: _remotePath,
                  label: l10n.networkShareRemotePath,
                  hintText: _defaultRemotePath,
                  help: l10n.networkShareRemotePathHelp,
                  prefixIcon: AppIcons.folder,
                  onChanged: (_) => _clearTestResult(),
                ),
                _GuidedField(
                  controller: _domain,
                  label: l10n.networkShareDomain,
                  hintText: l10n.networkShareDomain,
                  help: l10n.networkShareDomainHelp,
                  prefixIcon: AppIcons.key,
                  onChanged: (_) => _clearTestResult(),
                ),
                _HelpedToggle(
                  icon: AppIcons.security,
                  title: l10n.networkShareRequireSigning,
                  help: l10n.networkShareRequireSigningHelp,
                  value: _requireSigning,
                  onChanged: (value) => setState(() {
                    _requireSigning = value;
                    _testResult = null;
                  }),
                ),
                _HelpedToggle(
                  icon: AppIcons.lock,
                  title: l10n.networkShareRequireEncryption,
                  help: l10n.networkShareRequireEncryptionHelp,
                  value: _requireEncryption,
                  onChanged: (value) => setState(() {
                    _requireEncryption = value;
                    _testResult = null;
                  }),
                ),
              ],
            ),
            if (_testResult != null) ...[
              const SizedBox(height: AppSpacing.s),
              _ConnectionTestPanel(result: _testResult!),
            ],
            const SizedBox(height: AppSpacing.m),
            _DialogActions(
              testing: _testing,
              onTest: _testing
                  ? null
                  : () => _testConnection(popOnSuccess: false),
              onSave: _testing
                  ? null
                  : () => _testConnection(popOnSuccess: true),
            ),
          ],
        ),
      ),
    );
  }

  void _clearTestResult() {
    if (_testResult != null) setState(() => _testResult = null);
  }

  void _setAdvanced(bool value) {
    setState(() {
      if (value) {
        final parts = parseNetworkShareAddress(_address.text);
        if (parts != null) {
          _host.text = parts.host;
          _share.text = parts.share;
          _remotePath.text = parts.normalizedRemotePath.isEmpty
              ? _defaultRemotePath
              : parts.normalizedRemotePath;
        }
      } else if (_host.text.trim().isNotEmpty &&
          _share.text.trim().isNotEmpty) {
        _address.text = _addressFromConfig(
          NetworkShareBackupConfig(
            host: _host.text,
            share: _share.text,
            remotePath: _remotePath.text,
          ),
        );
      }
      _advanced = value;
      _testResult = null;
    });
  }

  Future<void> _testConnection({required bool popOnSuccess}) async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final result = await ref
        .read(settingsBackupControllerProvider)
        .testNetworkShareConfig(
          config: _buildConfig(),
          credentials: _buildCredentials(),
          preserveExistingCredentials: !_showCredentialFields,
        );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = result;
    });
    if (result.success && popOnSuccess) {
      Navigator.of(context).pop(
        NetworkShareConfigResult(
          config: _buildConfig(),
          credentials: _buildCredentials(),
          preserveExistingCredentials: !_showCredentialFields,
        ),
      );
    }
  }

  NetworkShareBackupConfig _buildConfig() {
    final displayName = _displayName.text.trim().isEmpty
        ? null
        : _displayName.text.trim();
    if (_advanced) {
      return NetworkShareBackupConfig(
        displayName: displayName,
        host: _host.text,
        share: _share.text,
        remotePath: _remotePath.text.trim().isEmpty
            ? _defaultRemotePath
            : _remotePath.text,
        requireSigning: _requireSigning,
        requireEncryption: _requireEncryption,
      );
    }
    final parts = parseNetworkShareAddress(_address.text)!;
    return NetworkShareBackupConfig(
      displayName: displayName,
      host: parts.host,
      share: parts.share,
      remotePath: parts.normalizedRemotePath.isEmpty
          ? _defaultRemotePath
          : parts.normalizedRemotePath,
      requireSigning: _requireSigning,
      requireEncryption: _requireEncryption,
    );
  }

  NetworkShareCredentials _buildCredentials() {
    if (!_showCredentialFields) return const NetworkShareCredentials();
    return NetworkShareCredentials(
      domain: _domain.text,
      username: _username.text,
      password: _password.text,
    );
  }

  String? _validateNetworkAddress(String? value) {
    if (_advanced) return null;
    if (value == null || value.trim().isEmpty) {
      return AppLocalizations.of(context)!.networkShareAddress;
    }
    final parts = parseNetworkShareAddress(value);
    if (parts == null || !parts.isComplete) {
      return AppLocalizations.of(context)!.networkShareAddressInvalid;
    }
    return null;
  }

  String _addressFromConfig(NetworkShareBackupConfig config) {
    final path = config.normalizedRemotePath;
    final base = '\\\\${config.host}\\${config.share}';
    return path.isEmpty ? base : '$base\\${path.replaceAll('/', '\\')}';
  }
}

class _RemoteConfigShell extends StatelessWidget {
  const _RemoteConfigShell({
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      // The dialog frame leaves the height unbounded; its MediaQuery holds the
      // height that is really free, and the scroll view needs that bound.
      constraints: BoxConstraints(
        maxWidth: 560,
        maxHeight: MediaQuery.sizeOf(context).height,
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: context.chroma.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(
                subtitle,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12.5,
                  height: 1.45,
                  color: context.chroma.textTertiary,
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

class _DialogActions extends StatelessWidget {
  const _DialogActions({
    required this.testing,
    required this.onTest,
    required this.onSave,
  });

  final bool testing;
  final VoidCallback? onTest;
  final VoidCallback? onSave;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Wrap(
      alignment: WrapAlignment.end,
      spacing: AppSpacing.s,
      runSpacing: AppSpacing.s,
      children: [
        Interactive(
          style: InteractiveStyle.action,
          onTap: () => Navigator.of(context).pop(),
          semanticLabel: l10n.cancel,
          child: Text(l10n.cancel),
        ),
        Interactive(
          style: InteractiveStyle.action,
          onTap: onTest,
          enabled: onTest != null,
          semanticLabel: l10n.testConnection,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (testing)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: context.chroma.accent,
                  ),
                )
              else
                const Icon(AppIcons.cloudSync, size: 15),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  testing ? l10n.testingConnection : l10n.testConnection,
                ),
              ),
            ],
          ),
        ),
        Interactive(
          style: InteractiveStyle.cta,
          onTap: onSave,
          enabled: onSave != null,
          semanticLabel: l10n.saveDestination,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(AppIcons.check, size: 15, color: Colors.white),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  l10n.saveDestination,
                  style: const TextStyle(
                    color: Colors.white,
                    fontFamily: AppTypography.fontFamily,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _S3PresetPicker extends StatelessWidget {
  const _S3PresetPicker({required this.selected, required this.onChanged});

  final S3BackupPreset selected;
  final ValueChanged<S3BackupPreset> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PillSegmented<S3BackupPreset>(
      value: selected,
      onChanged: onChanged,
      segments: [
        for (final preset in S3BackupPreset.values)
          PillSegment(value: preset, label: _presetLabel(l10n, preset)),
      ],
    );
  }
}

String _presetLabel(AppLocalizations l10n, S3BackupPreset preset) {
  return switch (preset) {
    S3BackupPreset.cloudflareR2 => l10n.s3PresetCloudflareR2,
    S3BackupPreset.amazonS3 => l10n.s3PresetAmazonS3,
    S3BackupPreset.backblazeB2 => l10n.s3PresetBackblazeB2,
    S3BackupPreset.other => l10n.s3PresetOther,
  };
}

class _FieldGroupLabel extends StatelessWidget {
  const _FieldGroupLabel({required this.label, required this.help});

  final String label;
  final String help;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            AppIcons.infoOutline,
            size: 15,
            color: context.chroma.textTertiary,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: context.chroma.textSecondary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  help,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 11.5,
                    height: 1.35,
                    color: context.chroma.textTertiary,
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

class _GuidedField extends StatelessWidget {
  const _GuidedField({
    required this.controller,
    required this.label,
    required this.hintText,
    required this.help,
    this.prefixIcon,
    this.obscure = false,
    this.requiredMessage,
    this.validator,
    this.suffix,
    this.onChanged,
  });

  final TextEditingController controller;
  final String label;
  final String hintText;
  final String help;
  final IconData? prefixIcon;
  final bool obscure;
  final String? requiredMessage;
  final FormFieldValidator<String>? validator;
  final Widget? suffix;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _FieldGroupLabel(label: label, help: help),
          SettingsTextField(
            controller: controller,
            hintText: hintText,
            prefixIcon: prefixIcon,
            obscureText: obscure,
            suffix: suffix,
            onChanged: onChanged,
            validator:
                validator ??
                (requiredMessage == null
                    ? null
                    : (value) => value == null || value.trim().isEmpty
                          ? requiredMessage
                          : null),
          ),
        ],
      ),
    );
  }
}

class _VisibilityToggle extends StatelessWidget {
  const _VisibilityToggle({required this.obscure, required this.onTap});

  final bool obscure;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Interactive(
      style: InteractiveStyle.icon,
      onTap: onTap,
      semanticLabel: obscure ? l10n.showPhrase : l10n.hidePhrase,
      child: Icon(
        obscure ? AppIcons.visibility : AppIcons.visibilityOff,
        size: 18,
      ),
    );
  }
}

class _AdvancedSection extends StatelessWidget {
  const _AdvancedSection({
    required this.expanded,
    required this.onChanged,
    required this.children,
  });

  final bool expanded;
  final ValueChanged<bool> onChanged;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Interactive(
          style: InteractiveStyle.action,
          onTap: () => onChanged(!expanded),
          semanticLabel: l10n.advancedOptions,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                expanded ? AppIcons.expandLess : AppIcons.expandMore,
                size: 16,
              ),
              const SizedBox(width: 6),
              Flexible(child: Text(l10n.advancedOptions)),
            ],
          ),
        ),
        if (expanded) ...[const SizedBox(height: AppSpacing.m), ...children],
      ],
    );
  }
}

class _HelpedToggle extends StatelessWidget {
  const _HelpedToggle({
    required this.icon,
    required this.title,
    required this.help,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String help;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsToggleRow(
            icon: icon,
            title: title,
            value: value,
            onChanged: onChanged,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              0,
              0,
              AppSpacing.s,
            ),
            child: Text(
              help,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11.5,
                height: 1.35,
                color: context.chroma.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CredentialsSavedPanel extends StatelessWidget {
  const _CredentialsSavedPanel({required this.onReplace});

  final VoidCallback onReplace;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.m),
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Row(
        children: [
          Icon(AppIcons.lock, size: 18, color: context.chroma.success),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              l10n.credentialsSavedHelp,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12.5,
                height: 1.35,
                color: context.chroma.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Interactive(
            style: InteractiveStyle.action,
            onTap: onReplace,
            semanticLabel: l10n.replaceCredentials,
            child: Text(l10n.replaceCredentials),
          ),
        ],
      ),
    );
  }
}

class _ConnectionTestPanel extends StatelessWidget {
  const _ConnectionTestPanel({required this.result});

  final AuthResult result;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final success = result.success;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: success
            ? context.chroma.success.withValues(alpha: 0.14)
            : context.chroma.danger.withValues(alpha: 0.14),
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: success
              ? context.chroma.success.withValues(alpha: 0.45)
              : context.chroma.danger.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            success ? AppIcons.checkCircle : AppIcons.warning,
            size: 18,
            color: success ? context.chroma.success : context.chroma.danger,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              success
                  ? l10n.connectionTestSucceeded
                  : l10n.connectionTestFailed(
                      result.error ?? l10n.unknownError,
                    ),
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12.5,
                height: 1.4,
                color: success ? context.chroma.success : context.chroma.danger,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

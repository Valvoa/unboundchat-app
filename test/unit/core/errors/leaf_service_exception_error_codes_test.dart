// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/chat/data/providers/chat_diagram_render_provider.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_models.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_auth_models.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/support/data/repositories/developer_contact_repository.dart';
import 'package:unboundchat/features/tip_jar/data/tip_jar_repository.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/services/export/export_service.dart';
import 'package:unboundchat/services/file/image_compression_service.dart';
import 'package:unboundchat/services/file/image_saver_service.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/services/update/installer_authenticity_verifier.dart';
import 'package:unboundchat/services/update/update_info.dart';

void main() {
  test('all leaf service exceptions expose the complete safe taxonomy', () {
    final observedFields = <Map<String, LogValue>>[];

    _expectEnumMappings<DiagramRenderFailureType>(
      values: DiagramRenderFailureType.values,
      mappings: const {
        DiagramRenderFailureType.invalidSyntax:
            AppErrorCode.chatDiagramInvalidSyntax,
        DiagramRenderFailureType.invalidOutput:
            AppErrorCode.chatDiagramInvalidOutput,
        DiagramRenderFailureType.upstreamRejected:
            AppErrorCode.chatDiagramUpstreamRejected,
        DiagramRenderFailureType.transportOutcomeUnknown:
            AppErrorCode.chatDiagramTransportOutcomeUnknown,
        DiagramRenderFailureType.processingFailure:
            AppErrorCode.chatDiagramProcessingFailure,
      },
      create: (type) => ChatDiagramRenderException(
        'private diagram source and model output',
        type: type,
      ),
      expectedFieldKeys: const {'diagramRenderType'},
      observedFields: observedFields,
    );

    _expectEnumMappings<ConnectorContentFetchErrorType>(
      values: ConnectorContentFetchErrorType.values,
      mappings: const {
        ConnectorContentFetchErrorType.permissionNotConfirmed:
            AppErrorCode.connectorContentPermissionNotConfirmed,
        ConnectorContentFetchErrorType.invalidRequest:
            AppErrorCode.connectorContentInvalidRequest,
        ConnectorContentFetchErrorType.accountNotFound:
            AppErrorCode.connectorContentAccountNotFound,
        ConnectorContentFetchErrorType.itemNotFound:
            AppErrorCode.connectorContentItemNotFound,
        ConnectorContentFetchErrorType.accountDisconnected:
            AppErrorCode.connectorContentAccountDisconnected,
        ConnectorContentFetchErrorType.unsupportedProvider:
            AppErrorCode.connectorContentUnsupportedProvider,
        ConnectorContentFetchErrorType.unsupportedItemKind:
            AppErrorCode.connectorContentUnsupportedItemKind,
        ConnectorContentFetchErrorType.unsupportedMimeType:
            AppErrorCode.connectorContentUnsupportedMimeType,
        ConnectorContentFetchErrorType.missingProviderHandle:
            AppErrorCode.connectorContentMissingProviderHandle,
        ConnectorContentFetchErrorType.notConnected:
            AppErrorCode.connectorContentNotConnected,
        ConnectorContentFetchErrorType.scopeMissing:
            AppErrorCode.connectorContentScopeMissing,
        ConnectorContentFetchErrorType.authUnavailable:
            AppErrorCode.connectorContentAuthUnavailable,
        ConnectorContentFetchErrorType.transientNetwork:
            AppErrorCode.connectorContentTransientNetwork,
        ConnectorContentFetchErrorType.providerError:
            AppErrorCode.connectorContentProviderError,
        ConnectorContentFetchErrorType.cancelled:
            AppErrorCode.connectorContentCancelled,
      },
      create: (type) => ConnectorContentFetchException.withProvider(
        type,
        safeMessage: 'private fetched file content',
        provider: 'google_drive',
      ),
      expectedFieldKeys: const {'fetchType', 'provider'},
      observedFields: observedFields,
    );

    _expectEnumMappings<GoogleConnectorAuthErrorType>(
      values: GoogleConnectorAuthErrorType.values,
      mappings: const {
        GoogleConnectorAuthErrorType.notConnected:
            AppErrorCode.connectorGoogleAuthNotConnected,
        GoogleConnectorAuthErrorType.scopeMissing:
            AppErrorCode.connectorGoogleAuthScopeMissing,
        GoogleConnectorAuthErrorType.userCancelled:
            AppErrorCode.connectorGoogleAuthUserCancelled,
        GoogleConnectorAuthErrorType.authUnavailable:
            AppErrorCode.connectorGoogleAuthUnavailable,
        GoogleConnectorAuthErrorType.transientNetwork:
            AppErrorCode.connectorGoogleAuthTransientNetwork,
        GoogleConnectorAuthErrorType.providerError:
            AppErrorCode.connectorGoogleAuthProviderError,
      },
      create: (type) => GoogleConnectorAuthException(
        type: type,
        requiredScopes: const ['private.oauth.scope'],
        missingScopes: const ['private.missing.scope'],
      ),
      expectedFieldKeys: const {'authErrorType'},
      observedFields: observedFields,
    );

    const googleCancelled = GoogleConnectorOperationCancelledException();
    _expectFieldless(
      googleCancelled,
      AppErrorCode.connectorGoogleOperationCancelled,
    );
    observedFields.add(googleCancelled.fields);

    _expectEnumMappings<ConnectorMetadataSyncErrorType>(
      values: ConnectorMetadataSyncErrorType.values,
      mappings: const {
        ConnectorMetadataSyncErrorType.notConnected:
            AppErrorCode.connectorMetadataSyncNotConnected,
        ConnectorMetadataSyncErrorType.scopeMissing:
            AppErrorCode.connectorMetadataSyncScopeMissing,
        ConnectorMetadataSyncErrorType.authUnavailable:
            AppErrorCode.connectorMetadataSyncAuthUnavailable,
        ConnectorMetadataSyncErrorType.transientNetwork:
            AppErrorCode.connectorMetadataSyncTransientNetwork,
        ConnectorMetadataSyncErrorType.rateLimited:
            AppErrorCode.connectorMetadataSyncRateLimited,
        ConnectorMetadataSyncErrorType.apiDisabled:
            AppErrorCode.connectorMetadataSyncApiDisabled,
        ConnectorMetadataSyncErrorType.permissionDenied:
            AppErrorCode.connectorMetadataSyncPermissionDenied,
        ConnectorMetadataSyncErrorType.providerError:
            AppErrorCode.connectorMetadataSyncProviderError,
        ConnectorMetadataSyncErrorType.validation:
            AppErrorCode.connectorMetadataSyncValidationFailed,
        ConnectorMetadataSyncErrorType.cancelled:
            AppErrorCode.connectorMetadataSyncCancellationReported,
        ConnectorMetadataSyncErrorType.accountDisconnected:
            AppErrorCode.connectorMetadataSyncAccountDisconnected,
        ConnectorMetadataSyncErrorType.unknown:
            AppErrorCode.connectorMetadataSyncFailureUnclassified,
      },
      create: (type) => ConnectorMetadataSyncException(
        type,
        status: 403,
        reason: 'accessNotConfigured',
      ),
      expectedFieldKeys: const {'metadataSyncType', 'status', 'reason'},
      observedFields: observedFields,
    );

    const metadataCancelled = ConnectorMetadataSyncCancelled();
    _expectFieldless(
      metadataCancelled,
      AppErrorCode.connectorMetadataSyncCancelled,
    );
    expect(
      metadataCancelled.errorCode,
      isNot(AppErrorCode.connectorMetadataSyncCancellationReported),
    );
    observedFields.add(metadataCancelled.fields);

    _expectEnumMappings<ProjectFileOperationError>(
      values: ProjectFileOperationError.values,
      mappings: const {
        ProjectFileOperationError.fileNotFound:
            AppErrorCode.projectFileNotFound,
        ProjectFileOperationError.invalidFileName:
            AppErrorCode.projectFileInvalidName,
        ProjectFileOperationError.targetConflict:
            AppErrorCode.projectFileTargetConflict,
        ProjectFileOperationError.revisionConflict:
            AppErrorCode.projectFileRevisionConflict,
        ProjectFileOperationError.pathIsolationFailed:
            AppErrorCode.projectFilePathIsolationFailed,
      },
      create: ProjectFileOperationException.new,
      expectedFieldKeys: const {},
      observedFields: observedFields,
    );

    const supportMappings = {
      'submission_failed': AppErrorCode.supportSubmissionFailed,
      'processor_rejected': AppErrorCode.supportProcessorRejected,
      'submission_outcome_unknown':
          AppErrorCode.supportSubmissionOutcomeUnknown,
    };
    _expectStringMappings(
      mappings: supportMappings,
      create: DeveloperContactSubmissionException.new,
      fallbackInput: 'future_submission_failure',
      fallbackCode: AppErrorCode.supportSubmissionUnclassified,
      expectedFieldKeys: const {'submissionCode'},
      observedFields: observedFields,
    );

    const tipJar = TipJarUnavailableException();
    _expectFieldless(tipJar, AppErrorCode.tipJarUnavailable);
    observedFields.add(tipJar.fields);

    _expectEnumMappings<DiagramRenderFailureType>(
      values: DiagramRenderFailureType.values,
      mappings: const {
        DiagramRenderFailureType.invalidSyntax:
            AppErrorCode.diagramRenderInvalidSyntax,
        DiagramRenderFailureType.invalidOutput:
            AppErrorCode.diagramRenderInvalidOutput,
        DiagramRenderFailureType.upstreamRejected:
            AppErrorCode.diagramRenderUpstreamRejected,
        DiagramRenderFailureType.transportOutcomeUnknown:
            AppErrorCode.diagramRenderTransportOutcomeUnknown,
        DiagramRenderFailureType.processingFailure:
            AppErrorCode.diagramRenderProcessingFailure,
      },
      create: (type) => DiagramRenderException(
        'private diagram source and transport detail',
        type: type,
      ),
      expectedFieldKeys: const {'diagramRenderType'},
      observedFields: observedFields,
    );

    const staleExport = StaleExportOperationException();
    _expectFieldless(staleExport, AppErrorCode.exportOperationStale);
    observedFields.add(staleExport.fields);

    final compression = ImageCompressionException(
      'private image path and file content',
    );
    _expectFieldless(
      compression,
      AppErrorCode.fileImageCompressionFailureUnclassified,
    );
    observedFields.add(compression.fields);

    _expectEnumMappings<FileSaveFailureType>(
      values: FileSaveFailureType.values,
      mappings: const {
        FileSaveFailureType.sourceUnavailable:
            AppErrorCode.fileSaveSourceUnavailable,
        FileSaveFailureType.permissionDenied:
            AppErrorCode.fileSavePermissionDenied,
        FileSaveFailureType.destinationOutcomeUnknown:
            AppErrorCode.fileSaveDestinationOutcomeUnknown,
        FileSaveFailureType.stagingOutcomeUnknown:
            AppErrorCode.fileSaveStagingOutcomeUnknown,
        FileSaveFailureType.galleryOutcomeUnknown:
            AppErrorCode.fileSaveGalleryOutcomeUnknown,
      },
      create: (type) => FileSaveException(
        'private source path and partial file content',
        type: type,
      ),
      expectedFieldKeys: const {'saveType'},
      observedFields: observedFields,
    );

    _expectStringMappings(
      mappings: const {
        'proxy_not_allowed': AppErrorCode.urlFetchProxyNotAllowed,
        'connection_target_mismatch':
            AppErrorCode.urlFetchConnectionTargetMismatch,
        'no_public_address': AppErrorCode.urlFetchNoPublicAddress,
      },
      create: PublicUrlFetchTransportException.new,
      fallbackInput: 'future_transport_failure',
      fallbackCode: AppErrorCode.urlFetchTransportUnclassified,
      expectedFieldKeys: const {'transportCode'},
      observedFields: observedFields,
    );

    const installerMappings = {
      'installer_manifest_unverified':
          AppErrorCode.updateInstallerManifestUnverified,
      'installer_updates_disabled': AppErrorCode.updateInstallerUpdatesDisabled,
      'installer_file_missing': AppErrorCode.updateInstallerFileMissing,
      'installer_size_mismatch': AppErrorCode.updateInstallerSizeMismatch,
      'installer_sha256_mismatch': AppErrorCode.updateInstallerSha256Mismatch,
      'installer_authenticode_invalid':
          AppErrorCode.updateInstallerAuthenticodeInvalid,
      'installer_publisher_mismatch':
          AppErrorCode.updateInstallerPublisherMismatch,
      'authenticode_platform_unsupported':
          AppErrorCode.updateInstallerAuthenticodePlatformUnsupported,
      'authenticode_check_failed':
          AppErrorCode.updateInstallerAuthenticodeCheckIncomplete,
      'authenticode_result_invalid':
          AppErrorCode.updateInstallerAuthenticodeResultUnreadable,
      'installer_download_origin_invalid':
          AppErrorCode.updateInstallerDownloadOriginInvalid,
    };
    _expectStringMappings(
      mappings: installerMappings,
      create: UpdateInstallerVerificationException.new,
      fallbackInput: 'future_installer_verification_failure',
      fallbackCode: AppErrorCode.updateInstallerVerificationUnclassified,
      expectedFieldKeys: const {'verificationCode'},
      observedFields: observedFields,
    );
    const confirmedBadInstallerCodes = {
      AppErrorCode.updateInstallerManifestUnverified,
      AppErrorCode.updateInstallerUpdatesDisabled,
      AppErrorCode.updateInstallerFileMissing,
      AppErrorCode.updateInstallerSizeMismatch,
      AppErrorCode.updateInstallerSha256Mismatch,
      AppErrorCode.updateInstallerAuthenticodeInvalid,
      AppErrorCode.updateInstallerPublisherMismatch,
      AppErrorCode.updateInstallerDownloadOriginInvalid,
    };
    const incompleteInstallerVerificationCodes = {
      AppErrorCode.updateInstallerAuthenticodePlatformUnsupported,
      AppErrorCode.updateInstallerAuthenticodeCheckIncomplete,
      AppErrorCode.updateInstallerAuthenticodeResultUnreadable,
    };
    expect(
      confirmedBadInstallerCodes.intersection(
        incompleteInstallerVerificationCodes,
      ),
      isEmpty,
      reason: 'confirmed-bad and could-not-verify must remain disjoint',
    );

    const manifestMappings = {
      'update_manifest_key_missing': AppErrorCode.updateManifestKeyMissing,
      'update_manifest_key_invalid': AppErrorCode.updateManifestKeyInvalid,
      'update_manifest_invalid': AppErrorCode.updateManifestInvalid,
      'update_manifest_signature_algorithm_invalid':
          AppErrorCode.updateManifestSignatureAlgorithmInvalid,
      'update_manifest_signature_missing':
          AppErrorCode.updateManifestSignatureMissing,
      'update_manifest_signature_invalid':
          AppErrorCode.updateManifestSignatureInvalid,
      'update_manifest_payload_invalid':
          AppErrorCode.updateManifestPayloadInvalid,
      'update_manifest_version_unsupported':
          AppErrorCode.updateManifestVersionUnsupported,
      'update_manifest_version_invalid':
          AppErrorCode.updateManifestVersionInvalid,
      'update_manifest_number_invalid':
          AppErrorCode.updateManifestNumberInvalid,
      'update_manifest_sha256_invalid':
          AppErrorCode.updateManifestSha256Invalid,
      'update_manifest_publisher_invalid':
          AppErrorCode.updateManifestPublisherInvalid,
      'update_manifest_kill_switch_invalid':
          AppErrorCode.updateManifestKillSwitchInvalid,
      'update_download_origin_invalid':
          AppErrorCode.updateDownloadOriginInvalid,
      'update_manifest_origin_invalid':
          AppErrorCode.updateManifestOriginInvalid,
      'update_manifest_too_large': AppErrorCode.updateManifestTooLarge,
      'update_manifest_field_invalid:version':
          AppErrorCode.updateManifestVersionFieldInvalid,
      'update_manifest_field_invalid:build_number':
          AppErrorCode.updateManifestBuildNumberFieldInvalid,
      'update_manifest_field_invalid:download_url':
          AppErrorCode.updateManifestDownloadUrlFieldInvalid,
      'update_manifest_field_invalid:release_notes':
          AppErrorCode.updateManifestReleaseNotesFieldInvalid,
      'update_manifest_field_invalid:release_date':
          AppErrorCode.updateManifestReleaseDateFieldInvalid,
      'update_manifest_field_invalid:min_version':
          AppErrorCode.updateManifestMinVersionFieldInvalid,
      'update_manifest_field_invalid:file_size':
          AppErrorCode.updateManifestFileSizeFieldInvalid,
      'update_manifest_field_invalid:android_version':
          AppErrorCode.updateManifestAndroidVersionFieldInvalid,
      'update_manifest_field_invalid:android_build_number':
          AppErrorCode.updateManifestAndroidBuildNumberFieldInvalid,
      'update_manifest_field_invalid:android_min_version':
          AppErrorCode.updateManifestAndroidMinVersionFieldInvalid,
      'update_manifest_field_invalid:installer_sha256':
          AppErrorCode.updateManifestInstallerSha256FieldInvalid,
      'update_manifest_field_invalid:authenticode_publisher':
          AppErrorCode.updateManifestAuthenticodePublisherFieldInvalid,
    };
    _expectStringMappings(
      mappings: manifestMappings,
      create: UpdateManifestException.new,
      fallbackInput: 'future_update_manifest_failure',
      fallbackCode: AppErrorCode.updateManifestFailureUnclassified,
      expectedFieldKeys: const {'manifestCode'},
      observedFields: observedFields,
    );

    final forbiddenKeyFragment = RegExp(
      r'(secret|token|path|url|file|content|message|prompt|output|scope)',
      caseSensitive: false,
    );
    for (final fields in observedFields) {
      expect(fields.keys, everyElement(isNot(matches(forbiddenKeyFragment))));
      expect(
        fields.values.map((value) => value.encoded),
        everyElement(isNot(contains('private'))),
      );
    }
  });

  test('leaf registry additions are complete, valid, and distinct', () {
    const pattern = r'^[a-z][a-z0-9_]{0,63}$';

    expect(_leafCodes, hasLength(107));
    expect(_leafCodes, everyElement(matches(pattern)));
  });
}

void _expectEnumMappings<T extends Enum>({
  required List<T> values,
  required Map<T, String> mappings,
  required LoggableError Function(T value) create,
  required Set<String> expectedFieldKeys,
  required List<Map<String, LogValue>> observedFields,
}) {
  expect(mappings.keys.toSet(), values.toSet());
  expect(mappings.values.toSet(), hasLength(mappings.length));
  for (final entry in mappings.entries) {
    final error = create(entry.key);
    _expectCode(error, entry.value);
    expect(error.fields.keys, expectedFieldKeys, reason: entry.key.name);
    observedFields.add(error.fields);
  }
}

void _expectStringMappings({
  required Map<String, String> mappings,
  required LoggableError Function(String value) create,
  required String fallbackInput,
  required String fallbackCode,
  required Set<String> expectedFieldKeys,
  required List<Map<String, LogValue>> observedFields,
}) {
  expect(mappings.values.toSet(), hasLength(mappings.length));
  for (final entry in mappings.entries) {
    final error = create(entry.key);
    _expectCode(error, entry.value);
    expect(error.fields.keys, expectedFieldKeys, reason: entry.key);
    observedFields.add(error.fields);
  }
  final fallback = create(fallbackInput);
  _expectCode(fallback, fallbackCode);
  expect(fallback.fields.keys, expectedFieldKeys);
  observedFields.add(fallback.fields);
}

void _expectFieldless(LoggableError error, String expectedCode) {
  _expectCode(error, expectedCode);
  expect(error.fields, isEmpty);
}

void _expectCode(LoggableError error, String expectedCode) {
  expect(error, isA<Exception>());
  expect(error.errorCode, expectedCode);
}

const _leafCodes = <String>{
  AppErrorCode.chatDiagramInvalidSyntax,
  AppErrorCode.chatDiagramInvalidOutput,
  AppErrorCode.chatDiagramUpstreamRejected,
  AppErrorCode.chatDiagramTransportOutcomeUnknown,
  AppErrorCode.chatDiagramProcessingFailure,
  AppErrorCode.connectorContentPermissionNotConfirmed,
  AppErrorCode.connectorContentInvalidRequest,
  AppErrorCode.connectorContentAccountNotFound,
  AppErrorCode.connectorContentItemNotFound,
  AppErrorCode.connectorContentAccountDisconnected,
  AppErrorCode.connectorContentUnsupportedProvider,
  AppErrorCode.connectorContentUnsupportedItemKind,
  AppErrorCode.connectorContentUnsupportedMimeType,
  AppErrorCode.connectorContentMissingProviderHandle,
  AppErrorCode.connectorContentNotConnected,
  AppErrorCode.connectorContentScopeMissing,
  AppErrorCode.connectorContentAuthUnavailable,
  AppErrorCode.connectorContentTransientNetwork,
  AppErrorCode.connectorContentProviderError,
  AppErrorCode.connectorContentCancelled,
  AppErrorCode.connectorGoogleAuthNotConnected,
  AppErrorCode.connectorGoogleAuthScopeMissing,
  AppErrorCode.connectorGoogleAuthUserCancelled,
  AppErrorCode.connectorGoogleAuthUnavailable,
  AppErrorCode.connectorGoogleAuthTransientNetwork,
  AppErrorCode.connectorGoogleAuthProviderError,
  AppErrorCode.connectorGoogleOperationCancelled,
  AppErrorCode.connectorMetadataSyncNotConnected,
  AppErrorCode.connectorMetadataSyncScopeMissing,
  AppErrorCode.connectorMetadataSyncAuthUnavailable,
  AppErrorCode.connectorMetadataSyncTransientNetwork,
  AppErrorCode.connectorMetadataSyncRateLimited,
  AppErrorCode.connectorMetadataSyncApiDisabled,
  AppErrorCode.connectorMetadataSyncPermissionDenied,
  AppErrorCode.connectorMetadataSyncProviderError,
  AppErrorCode.connectorMetadataSyncValidationFailed,
  AppErrorCode.connectorMetadataSyncCancellationReported,
  AppErrorCode.connectorMetadataSyncAccountDisconnected,
  AppErrorCode.connectorMetadataSyncFailureUnclassified,
  AppErrorCode.connectorMetadataSyncCancelled,
  AppErrorCode.projectFileNotFound,
  AppErrorCode.projectFileInvalidName,
  AppErrorCode.projectFileTargetConflict,
  AppErrorCode.projectFileRevisionConflict,
  AppErrorCode.projectFilePathIsolationFailed,
  AppErrorCode.supportSubmissionFailed,
  AppErrorCode.supportProcessorRejected,
  AppErrorCode.supportSubmissionOutcomeUnknown,
  AppErrorCode.supportSubmissionUnclassified,
  AppErrorCode.tipJarUnavailable,
  AppErrorCode.diagramRenderInvalidSyntax,
  AppErrorCode.diagramRenderInvalidOutput,
  AppErrorCode.diagramRenderUpstreamRejected,
  AppErrorCode.diagramRenderTransportOutcomeUnknown,
  AppErrorCode.diagramRenderProcessingFailure,
  AppErrorCode.exportOperationStale,
  AppErrorCode.fileImageCompressionFailureUnclassified,
  AppErrorCode.fileSaveSourceUnavailable,
  AppErrorCode.fileSavePermissionDenied,
  AppErrorCode.fileSaveDestinationOutcomeUnknown,
  AppErrorCode.fileSaveStagingOutcomeUnknown,
  AppErrorCode.fileSaveGalleryOutcomeUnknown,
  AppErrorCode.urlFetchProxyNotAllowed,
  AppErrorCode.urlFetchConnectionTargetMismatch,
  AppErrorCode.urlFetchNoPublicAddress,
  AppErrorCode.urlFetchTransportUnclassified,
  AppErrorCode.updateInstallerManifestUnverified,
  AppErrorCode.updateInstallerUpdatesDisabled,
  AppErrorCode.updateInstallerFileMissing,
  AppErrorCode.updateInstallerSizeMismatch,
  AppErrorCode.updateInstallerSha256Mismatch,
  AppErrorCode.updateInstallerAuthenticodeInvalid,
  AppErrorCode.updateInstallerPublisherMismatch,
  AppErrorCode.updateInstallerAuthenticodePlatformUnsupported,
  AppErrorCode.updateInstallerAuthenticodeCheckIncomplete,
  AppErrorCode.updateInstallerAuthenticodeResultUnreadable,
  AppErrorCode.updateInstallerDownloadOriginInvalid,
  AppErrorCode.updateInstallerVerificationUnclassified,
  AppErrorCode.updateManifestKeyMissing,
  AppErrorCode.updateManifestKeyInvalid,
  AppErrorCode.updateManifestInvalid,
  AppErrorCode.updateManifestSignatureAlgorithmInvalid,
  AppErrorCode.updateManifestSignatureMissing,
  AppErrorCode.updateManifestSignatureInvalid,
  AppErrorCode.updateManifestPayloadInvalid,
  AppErrorCode.updateManifestVersionUnsupported,
  AppErrorCode.updateManifestVersionInvalid,
  AppErrorCode.updateManifestNumberInvalid,
  AppErrorCode.updateManifestSha256Invalid,
  AppErrorCode.updateManifestPublisherInvalid,
  AppErrorCode.updateManifestKillSwitchInvalid,
  AppErrorCode.updateDownloadOriginInvalid,
  AppErrorCode.updateManifestOriginInvalid,
  AppErrorCode.updateManifestTooLarge,
  AppErrorCode.updateManifestVersionFieldInvalid,
  AppErrorCode.updateManifestBuildNumberFieldInvalid,
  AppErrorCode.updateManifestDownloadUrlFieldInvalid,
  AppErrorCode.updateManifestReleaseNotesFieldInvalid,
  AppErrorCode.updateManifestReleaseDateFieldInvalid,
  AppErrorCode.updateManifestMinVersionFieldInvalid,
  AppErrorCode.updateManifestFileSizeFieldInvalid,
  AppErrorCode.updateManifestAndroidVersionFieldInvalid,
  AppErrorCode.updateManifestAndroidBuildNumberFieldInvalid,
  AppErrorCode.updateManifestAndroidMinVersionFieldInvalid,
  AppErrorCode.updateManifestInstallerSha256FieldInvalid,
  AppErrorCode.updateManifestAuthenticodePublisherFieldInvalid,
  AppErrorCode.updateManifestFailureUnclassified,
};

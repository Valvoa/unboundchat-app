// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'cloud_grant_client.dart';
import 'service_grant.dart';

enum CloudFamilyFailure { unavailable, outcomeUnknown, endpointUnavailable }

enum CloudFamilyRole { owner, member }

/// One person in a Cloud family: an opaque member id, their role and the
/// device ids that share the family pool. Never carries names or content.
final class CloudFamilyMember {
  const CloudFamilyMember({
    required this.id,
    required this.role,
    required this.deviceIds,
  });
  final String id;
  final CloudFamilyRole role;
  final List<String> deviceIds;
  int get deviceCount => deviceIds.length;
}

/// The family as the backend reports it, with member and device counts.
final class CloudFamilyRoster {
  const CloudFamilyRoster(this.members);
  final List<CloudFamilyMember> members;
  int get memberCount => members.length;
  int get deviceCount =>
      members.fold(0, (count, member) => count + member.deviceCount);
}

/// A family call that did not complete; [failure] says whether the outcome is
/// known, so callers never claim success after a timeout.
final class CloudFamilyException with LoggableError implements Exception {
  const CloudFamilyException(this.failure);
  final CloudFamilyFailure failure;
  @override
  String get errorCode => AppErrorCode.asyncReadFailed;
  @override
  String toString() => 'Cloud family operation unavailable';
}

/// A one-use family invite code and how long it stays valid.
final class CloudFamilyInvite {
  const CloudFamilyInvite({required this.code, required this.expiresIn});
  final String code;
  final Duration expiresIn;
  // No family deep-link route is shipped yet. Do not advertise a dead link.
  Uri? get link => null;
}

/// Signed device operations; neither accounts nor content keys are shared.
final class CloudFamilyRepository {
  CloudFamilyRepository(this.client, {this.onChanged});
  final CloudGrantClient client;
  final Future<void> Function()? onChanged;

  /// Creates the billing container, not a paid Family subscription.
  Future<void> createFamily() async {
    await _run('create', () => client.execute(CloudOperation.enroll));
    await onChanged?.call();
  }

  Future<CloudFamilyInvite> createInvite() async {
    final random = Random.secure();
    final code = cloudBase64(List.generate(32, (_) => random.nextInt(256)));
    await _run('invite', () async {
      final result = await client.execute(
        CloudOperation.invite,
        data: {'token': code},
      );
      if (result['expires_in'] != 600) {
        throw const FormatException('Cloud invite response unavailable');
      }
      return result;
    });
    return CloudFamilyInvite(
      code: code,
      expiresIn: const Duration(minutes: 10),
    );
  }

  Future<void> join(String code) async {
    await _run(
      'join',
      () => client.execute(CloudOperation.join, data: {'token': code}),
    );
    await onChanged?.call();
  }

  Future<void> removeMember(String memberId) async {
    await _run(
      'remove',
      () => client.execute(
        CloudOperation.revokeMember,
        data: {'member_id': memberId},
      ),
    );
    await onChanged?.call();
  }

  // v1 has no roster query or self-member revocation. Revoking one device is
  // not leaving a family; do not silently substitute that operation.
  Future<CloudFamilyRoster> listMembersAndDevices() async =>
      _reject('list', CloudFamilyFailure.endpointUnavailable);
  Future<void> leave() async =>
      _reject('leave', CloudFamilyFailure.endpointUnavailable);

  Never _reject(String operation, CloudFamilyFailure failure) {
    final error = CloudFamilyException(failure);
    AppLogger.instance.event(
      LogEvents.subscriptionCloudFamilyFailed,
      fields: {
        'operation': LogValue.token(operation),
        'reason': LogValue.name(failure),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(error.errorCode),
      },
    );
    throw error;
  }

  Future<Map<String, dynamic>> _run(
    String operation,
    Future<Map<String, dynamic>> Function() action,
  ) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.subscriptionCloudFamilyStarted,
      fields: {'operation': LogValue.token(operation)},
    );
    try {
      final value = await action();
      if (value['status'] == 'revoked') {
        throw const CloudFamilyException(CloudFamilyFailure.unavailable);
      }
      AppLogger.instance.event(
        LogEvents.subscriptionCloudFamilyOk,
        fields: {
          'operation': LogValue.token(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return value;
    } on TimeoutException catch (error) {
      AppLogger.instance.event(
        LogEvents.subscriptionCloudFamilyTimedOut,
        fields: {
          'operation': LogValue.token(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.providerTimeout),
        },
      );
      throw const CloudFamilyException(CloudFamilyFailure.outcomeUnknown);
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.subscriptionCloudFamilyFailed,
        fields: {
          'operation': LogValue.token(operation),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      throw const CloudFamilyException(CloudFamilyFailure.unavailable);
    }
  }
}

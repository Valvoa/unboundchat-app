// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:file_picker/file_picker.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/utils/native_dialog_scope.dart';
import '../../../../services/file/download_destination_service.dart';
import '../../../../services/file/android_download_tree.dart';
import '../../../../services/file/download_location.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

export '../../../../services/file/download_location.dart';
export '../../../../services/file/download_destination_service.dart'
    show DownloadDestinationException;

final downloadDefaultPathProvider = FutureProvider<String>(
  (ref) => DownloadDestinationService().defaultPath(),
  // A missing OS folder needs a visible error, not repeated loading frames.
  retry: (_, _) => null,
);

final downloadFolderPickerProvider = Provider<Future<String?> Function()>(
  (_) =>
      () => defaultTargetPlatform == TargetPlatform.android
      ? const AndroidDownloadTree().choose()
      : NativeDialogScope.run(() => FilePicker.getDirectoryPath()),
);

/// One acknowledged device-local choice per account/Guest partition.
class DownloadLocationNotifier extends AsyncNotifier<DownloadLocation> {
  Object? _owner;
  bool _saving = false;
  static int _nextOperation = 0;

  @override
  Future<DownloadLocation> build() async {
    final identity = ref.watch(localDataIdentityProvider);
    final owner = Object();
    _owner = owner;
    _saving = false;
    ref.onDispose(() {
      if (identical(owner, _owner)) _owner = null;
    });
    try {
      final prefs = await ref.watch(localDataPreferencesProvider(identity));
      if (!identical(owner, _owner)) throw StateError('Download owner changed');
      final value = DownloadLocation.decode(
        prefs.getString(downloadLocationPreferenceKey),
      ).forPlatform(defaultTargetPlatform);
      _logMode(value);
      return value;
    } catch (error) {
      _logFailure(error);
      rethrow;
    }
  }

  Future<void> chooseFolder() async {
    if (defaultTargetPlatform != TargetPlatform.windows &&
        defaultTargetPlatform != TargetPlatform.linux &&
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    final owner = _owner;
    final before = await future;
    if (!identical(owner, _owner)) return;
    final operation = ++_nextOperation;
    final watch = Stopwatch()..start();
    Map<String, LogValue> fields() =>
        _preferenceFields(operation, watch, 'choose');
    AppLogger.instance.event(
      LogEvents.storageDownloadPreferenceStarted,
      fields: fields(),
    );
    final String? path;
    try {
      path = await ref.read(downloadFolderPickerProvider)();
    } catch (error) {
      _logFailure(error, fields: fields());
      rethrow;
    }
    if (path == null || !identical(owner, _owner)) {
      AppLogger.instance.event(
        LogEvents.storageDownloadCancelled,
        fields: fields(),
      );
      return;
    }
    AppLogger.instance.event(
      LogEvents.storageDownloadPreferenceOk,
      fields: fields(),
    );
    // The persistence operation owns any subsequent failure diagnostics.
    await setLocation(
      DownloadLocation(
        customPath: defaultTargetPlatform == TargetPlatform.android
            ? null
            : path,
        androidTreeUri: defaultTargetPlatform == TargetPlatform.android
            ? path
            : null,
        askEveryTime: before.askEveryTime,
      ),
    );
  }

  Future<void> setAskEveryTime(bool value) async {
    final owner = _owner;
    final before = await future;
    if (!identical(owner, _owner)) return;
    await setLocation(
      DownloadLocation(
        customPath: before.customPath,
        androidTreeUri: before.androidTreeUri,
        askEveryTime: value,
      ),
    );
  }

  Future<void> resetFolder() async {
    final owner = _owner;
    final before = await future;
    if (!identical(owner, _owner)) return;
    await setLocation(DownloadLocation(askEveryTime: before.askEveryTime));
  }

  Future<void> setLocation(DownloadLocation value) async {
    if (_saving || !state.hasValue) return;
    final owner = _owner;
    final identity = ref.read(localDataIdentityProvider);
    final admission = ref.read(localDataWorkAdmissionBarrierProvider);
    final generation = admission.graphGeneration;
    final settled = Completer<void>();
    void Function()? removeHook;
    _saving = true;
    state = const AsyncLoading();
    final operation = ++_nextOperation;
    final watch = Stopwatch()..start();
    Map<String, LogValue> fields() =>
        _preferenceFields(operation, watch, 'persist');
    AppLogger.instance.event(
      LogEvents.storageDownloadPreferenceStarted,
      fields: fields(),
    );
    try {
      final lease = admission.acquire(identity);
      try {
        removeHook = admission.addCloseHook(() => settled.future);
      } finally {
        lease.release();
      }
      final prefs = await ref.read(localDataPreferencesProvider(identity));
      admission.requireGeneration(identity, generation);
      if (!identical(owner, _owner)) throw StateError('Download owner changed');
      final saved = value.forPlatform(defaultTargetPlatform);
      final encoded = saved.encode();
      if (!await prefs.setString(downloadLocationPreferenceKey, encoded)) {
        throw StateError('Download preference write refused');
      }
      await prefs.reload();
      if (prefs.getString(downloadLocationPreferenceKey) != encoded) {
        throw StateError('Download preference readback failed');
      }
      admission.requireGeneration(identity, generation);
      if (!identical(owner, _owner)) throw StateError('Download owner changed');
      state = AsyncData(saved);
      AppLogger.instance.event(
        LogEvents.storageDownloadPreferenceOk,
        fields: fields(),
      );
      _logMode(saved);
    } catch (error, stack) {
      _logFailure(error, fields: fields());
      if (identical(owner, _owner)) state = AsyncError(error, stack);
      rethrow;
    } finally {
      if (identical(owner, _owner)) _saving = false;
      settled.complete();
      removeHook?.call();
    }
  }

  static void _logMode(DownloadLocation value) => AppLogger.instance.event(
    LogEvents.storageDownloadModeObserved,
    fields: {'mode': LogValue.token(value.modeToken)},
  );

  static Map<String, LogValue> _preferenceFields(
    int operation,
    Stopwatch watch,
    String phase,
  ) => {
    'operationId': LogValue.count(operation),
    'elapsedMs': LogValue.elapsed(watch.elapsed),
    'phase': LogValue.token(phase),
  };

  static void _logFailure(
    Object error, {
    Map<String, LogValue> fields = const {},
  }) => AppLogger.instance.event(
    LogEvents.storageDownloadPreferenceFailed,
    fields: {
      ...fields,
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(AppErrorCode.downloadPreferenceFailed),
    },
  );
}

final downloadLocationProvider =
    AsyncNotifierProvider<DownloadLocationNotifier, DownloadLocation>(
      DownloadLocationNotifier.new,
      retry: (_, _) => null,
    );

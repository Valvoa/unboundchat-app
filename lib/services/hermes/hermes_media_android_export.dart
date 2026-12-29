// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';
import '../../features/hermes/hermes_media.dart';
import '../../features/hermes/hermes_media_android_export_port.dart';
import '../../core/async/bounded.dart';
import '../logging/log_events.dart';
import '../logging/app_logger.dart';

/// Exact owner-bound Android messages. No generic path/URI API is exposed.
final class HermesMediaAndroidExport implements HermesMediaAndroidExportPort {
  HermesMediaAndroidExport({
    required this.namespace,
    MethodChannel? channel,
    this.uiDeadline = const Duration(minutes: 2),
  }) : _channel =
           channel ??
           const MethodChannel('com.marko.unboundchat/hermes_media_export'),
       epoch = ++_nextEpoch {
    final predecessors = _owners.toList();
    _owners.add(this);
    ready = _bind(predecessors);
    // Provider consumers observe ready; report errors even if the route leaves early.
    runDetachedAction(
      event: LogEvents.storageHermesMediaDegraded,
      action: () async {
        await ready;
      },
    );
  }
  static int _nextEpoch = 0;
  static final Set<HermesMediaAndroidExport> _owners = {};
  static Future<void> quiescePartition(String namespace) async {
    final closing = _owners
        .where((owner) => owner.namespace == namespace)
        .toList()
        .map((owner) => owner.quiesce())
        .toList();
    // Cold-start cleanup debt exists even if no Dart exporter was instantiated.
    if (Platform.isAndroid) {
      closing.add(_quiesceNativePartition(namespace));
    }
    await Future.wait(closing);
  }

  static Future<void> _quiesceNativePartition(String namespace) async {
    try {
      const channel = MethodChannel(
        'com.marko.unboundchat/hermes_media_export',
      );
      final raw = await channel.invokeMethod<Object?>('quiescePartition', {
        'namespace': namespace,
      });
      final value = _map(raw, {'namespace', 'settled'});
      if (value['namespace'] != namespace || value['settled'] != true) {
        throw const FormatException('Native partition cleanup not settled');
      }
    } catch (error) {
      throw const HermesMediaUnavailableException();
    }
  }

  final String namespace;
  final int epoch;
  final MethodChannel _channel;
  final Duration uiDeadline;
  late final Future<void> ready;
  String? _session;
  bool _closed = false;
  bool _save = false;
  bool _share = false;
  bool _view = false;
  Future<void>? _closing;
  final Set<_ExportWork> _work = {};
  @override
  bool get canSave => !_closed && _save;
  @override
  bool get canShare => !_closed && _share;
  @override
  bool get canView => !_closed && _view;
  Map<String, Object> get _owner => {
    'session': _session!,
    'epoch': epoch,
    'namespace': namespace,
  };

  Future<void> _bind(List<HermesMediaAndroidExport> predecessors) async {
    try {
      await Future.wait(predecessors.map((owner) => owner.quiesce()));
      final raw = await _channel.invokeMethod<Object?>('bindOwner', {
        'epoch': epoch,
        'namespace': namespace,
      });
      final value = _map(raw, {
        'session',
        'epoch',
        'namespace',
        'canSave',
        'canShare',
        'canView',
      });
      if (value['epoch'] != epoch ||
          value['namespace'] != namespace ||
          value['session'] is! String ||
          !RegExp(r'^[0-9a-f-]{36}$').hasMatch(value['session'] as String) ||
          value['canSave'] is! bool ||
          value['canShare'] is! bool ||
          value['canView'] is! bool) {
        throw const FormatException('Invalid native media owner');
      }
      _session = value['session'] as String;
      if (!_closed) {
        _save = value['canSave'] as bool;
        _share = value['canShare'] as bool;
        _view = value['canView'] as bool;
      }
    } catch (error) {
      // Native error text can contain paths; only this bounded error crosses layers.
      throw const HermesMediaUnavailableException();
    }
  }

  @override
  HermesMediaAndroidExportOperation start({
    required HermesStoredMedia asset,
    required String source,
    required HermesMediaExportMode mode,
    required HermesMediaExportScope scope,
  }) {
    final work = _ExportWork(const Uuid().v4(), asset, scope, mode);
    _work.add(work);
    void cancel() {
      if (work.cancelled) return;
      work.cancelled = true;
      runDetachedAction(
        event: LogEvents.storageHermesMediaDegraded,
        action: () => _cancel(work),
      );
    }

    work.cancel = cancel;
    scope.add(cancel);
    work.timer = Timer(uiDeadline, () {
      work.finish(HermesMediaExportResult.unconfirmed);
      cancel();
    });
    runDetachedAction(
      event: LogEvents.storageHermesMediaDegraded,
      action: () => _execute(work, source),
    );
    return HermesMediaAndroidExportOperation(
      result: work.result.future,
      settled: work.settled.future,
      cancel: cancel,
    );
  }

  Future<void> _execute(_ExportWork work, String source) async {
    try {
      await ready;
      final permitted = switch (work.mode) {
        HermesMediaExportMode.save => canSave,
        HermesMediaExportMode.share => canShare,
        HermesMediaExportMode.view => canView,
      };
      if (_closed || work.cancelled || work.scope.isClosed || !permitted) {
        work.finish(HermesMediaExportResult.cancelled);
        _settle(work);
        return;
      }
      work.invoked = true;
      final raw = await _channel.invokeMethod<Object?>('export', {
        ..._owner,
        'id': work.id,
        'route': work.scope.id,
        'asset': work.asset.version.assetId,
        'generation': work.asset.version.generation,
        'source': source,
        'size': work.asset.size,
        'hash': work.asset.sha256,
        'name': work.asset.displayName,
        'mime': work.asset.mimeType,
        'mode': work.mode.name,
      });
      final value = _map(raw, {
        'session',
        'epoch',
        'namespace',
        'id',
        'route',
        'asset',
        'generation',
        'status',
        'settled',
      });
      _identity(value);
      if (value['id'] != work.id ||
          value['route'] != work.scope.id ||
          value['asset'] != work.asset.version.assetId ||
          value['generation'] != work.asset.version.generation ||
          value['settled'] != true) {
        throw const FormatException('Invalid native export result');
      }
      final result = switch (value['status']) {
        'saved' when work.mode == HermesMediaExportMode.save =>
          HermesMediaExportResult.saved,
        'shared' when work.mode == HermesMediaExportMode.share =>
          HermesMediaExportResult.shared,
        'viewed' when work.mode == HermesMediaExportMode.view =>
          HermesMediaExportResult.viewed,
        'no_handler' when work.mode == HermesMediaExportMode.view =>
          HermesMediaExportResult.noHandler,
        'cancelled' => HermesMediaExportResult.cancelled,
        'unconfirmed' || 'unavailable' => HermesMediaExportResult.unconfirmed,
        _ => throw const FormatException('Invalid native export status'),
      };
      // A viewer reads the file after its chooser has returned, so a granted
      // look keeps the same route ownership a share does: the route's close is
      // what revokes it.
      final granted =
          result == HermesMediaExportResult.shared ||
          result == HermesMediaExportResult.viewed;
      work.finish(
        (_closed || work.cancelled) &&
                (granted || result == HermesMediaExportResult.saved)
            ? HermesMediaExportResult.unconfirmed
            : result,
      );
      _settle(work, retainRoute: granted);
    } catch (error) {
      AppLogger.instance.event(LogEvents.storageHermesMediaDegraded);
      work.finish(HermesMediaExportResult.unconfirmed);
      if (!work.invoked) {
        _settle(work);
      } else {
        await _cancel(work);
      }
    }
  }

  Future<void> _cancel(_ExportWork work) async {
    work.cancelled = true;
    await ready;
    if (!work.invoked) {
      work.finish(HermesMediaExportResult.cancelled);
      _settle(work);
      return;
    }
    try {
      final raw = await _channel.invokeMethod<Object?>('cancel', {
        ..._owner,
        'id': work.id,
      });
      final value = _map(raw, {'session', 'epoch', 'namespace', 'settled'});
      _identity(value);
      if (value['settled'] != true) {
        throw const FormatException('Native cleanup not settled');
      }
      work.finish(HermesMediaExportResult.unconfirmed);
      _settle(work);
    } catch (error) {
      // The caller's vault hold remains pending. A timeout never frees the source.
      throw const HermesMediaUnavailableException();
    }
  }

  void _settle(_ExportWork work, {bool retainRoute = false}) {
    work.timer?.cancel();
    if (!work.settled.isCompleted) work.settled.complete();
    if (!retainRoute) {
      work.scope.remove(work.cancel);
      _work.remove(work);
    }
  }

  @override
  Future<void> quiesce() {
    _closed = true; // Synchronous admission fence, before even a pending bind.
    for (final work in _work.toList()) {
      work.cancel();
    }
    return _closing ??= _close();
  }

  Future<void> _close() async {
    try {
      try {
        await ready;
      } catch (error) {
        // An unconfirmed bind can still have opened native admission. Close by
        // exact partition before retiring this failed Dart owner.
        final raw = await _channel.invokeMethod<Object?>('quiescePartition', {
          'namespace': namespace,
        });
        final value = _map(raw, {'namespace', 'settled'});
        if (value['namespace'] != namespace || value['settled'] != true) {
          throw const FormatException('Native partition cleanup not settled');
        }
        _owners.remove(this);
        return;
      }
      final raw = await _channel.invokeMethod<Object?>('closeOwner', _owner);
      final value = _map(raw, {'session', 'epoch', 'namespace', 'settled'});
      _identity(value);
      if (value['settled'] != true) {
        throw const FormatException('Native cleanup not settled');
      }
      for (final work in _work.toList()) {
        work.finish(HermesMediaExportResult.unconfirmed);
        _settle(work);
      }
      _owners.remove(this);
    } catch (error) {
      _closing =
          null; // Explicit cleanup can retry; failure is not purge proof.
      throw const HermesMediaUnavailableException();
    }
  }

  void _identity(Map<Object?, Object?> value) {
    if (value['session'] != _session ||
        value['epoch'] != epoch ||
        value['namespace'] != namespace) {
      throw const FormatException('Native export identity mismatch');
    }
  }

  static Map<Object?, Object?> _map(Object? raw, Set<String> keys) {
    if (raw is! Map ||
        raw.length != keys.length ||
        raw.keys.toSet().difference(keys).isNotEmpty) {
      throw const FormatException('Invalid native export response');
    }
    return raw;
  }
}

final class _ExportWork {
  _ExportWork(this.id, this.asset, this.scope, this.mode);
  final String id;
  final HermesStoredMedia asset;
  final HermesMediaExportScope scope;
  final HermesMediaExportMode mode;
  final result = Completer<HermesMediaExportResult>();
  final settled = Completer<void>();
  late void Function() cancel;
  bool cancelled = false;
  bool invoked = false;
  Timer? timer;
  void finish(HermesMediaExportResult value) {
    if (!result.isCompleted) result.complete(value);
  }
}

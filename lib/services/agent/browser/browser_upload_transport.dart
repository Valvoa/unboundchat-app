import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../../../core/errors/exceptions.dart';
import '../../../features/agent/domain/agent_capability.dart';
import '../../../features/workspace/domain/workspace_file_store.dart';
import '../../../features/workspace/domain/workspace_path.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'browser_cdp_observations.dart';

/// Existing scoped workspace bytes, frozen for one disclosure attempt.
final class BrowserUploadFile {
  BrowserUploadFile({
    required this.id,
    required this.name,
    required this.mime,
    required Uint8List bytes,
  }) : bytes = Uint8List.fromList(bytes).asUnmodifiableView() {
    if (id.isEmpty ||
        id.length > 120 ||
        name.isEmpty ||
        name.length > 200 ||
        name.contains(RegExp(r'[\\/\x00-\x1f\x7f]')) ||
        const ['.', '..'].contains(name) ||
        bytes.length > maxBytes ||
        !RegExp(r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$').hasMatch(mime)) {
      throw const BrowserUploadException(AppErrorCode.browserUploadInvalid);
    }
  }
  static const maxBytes = 8 * 1024 * 1024;
  final String id;
  final String name;
  final String mime;
  final Uint8List bytes;
  String get digest => sha256.convert(bytes).toString();
  Map<String, Object?> get metadata => {
    'id': id,
    'name': name,
    'mime': mime,
    'size': bytes.length,
    'digest': digest,
  };

  /// Uses the same permission-scoped reader as attachments and workspace tools.
  static Future<BrowserUploadFile> readWorkspace({
    required WorkspaceFileStore store,
    required WorkspaceScopeBinding scope,
    required String path,
    required void Function() checkCurrent,
  }) async {
    final parsed = WorkspacePath.tryParse(path);
    // Project files require a different permission; this tool takes chat files.
    if (parsed == null || parsed.mount != WorkspaceMount.chat) {
      throw const BrowserUploadException(AppErrorCode.workspacePathInvalid);
    }
    checkCurrent();
    final before = await store.stat(scope, parsed);
    if (before == null || before.kind != WorkspaceEntryKind.file) {
      throw const BrowserUploadException(AppErrorCode.workspaceNotFound);
    }
    Uint8List bytes;
    if (store is WorkspaceSnapshotReader) {
      bytes = (await (store as WorkspaceSnapshotReader).readByteSnapshot(
        scope,
        parsed,
        maxBytes: maxBytes,
        expectedFileUuid: before.fileUuid,
        expectedRevision: before.revision,
        checkCurrent: checkCurrent,
      )).bytes;
    } else {
      bytes = await store.readBytes(scope, parsed, maxBytes: maxBytes);
    }
    final after = await store.stat(scope, parsed);
    checkCurrent();
    if (after == null ||
        before.fileUuid != after.fileUuid ||
        before.revision != after.revision ||
        before.mimeType != after.mimeType ||
        before.sizeBytes != bytes.length) {
      throw const BrowserUploadException(AppErrorCode.browserUploadChanged);
    }
    return BrowserUploadFile(
      id: before.fileUuid,
      name: parsed.name,
      mime: before.mimeType ?? 'application/octet-stream',
      bytes: bytes,
    );
  }
}

/// The caller supplies the existing run's file permission and workspace owner.
typedef BrowserUploadFileReader =
    Future<BrowserUploadFile> Function(AgentCapabilityCall call, String path);

/// Preserves exact review labels through the draft's token-only sanitizer.
/// These display tokens never authorize assignment; the binary binding does.
Map<String, String> browserUploadPreviewContext(
  BrowserUploadFile file,
  String origin,
) {
  final context = <String, String>{'operation': 'upload'};
  for (final entry in {'name': file.name, 'origin': origin}.entries) {
    final encoded = base64Url
        .encode(utf8.encode(entry.value))
        .replaceAll('=', '');
    if (encoded.isEmpty || encoded.length > 1280) {
      throw const BrowserUploadException(AppErrorCode.browserUploadInvalid);
    }
    for (var offset = 0; offset < encoded.length; offset += 160) {
      final end = offset + 160 < encoded.length ? offset + 160 : encoded.length;
      context['upload_${entry.key}_${offset ~/ 160}'] = encoded.substring(
        offset,
        end,
      );
    }
  }
  return context;
}

/// A stable, safe refusal; no page or file content is included in the error.
class BrowserUploadException with LoggableError implements Exception {
  const BrowserUploadException(this.errorCode);
  @override
  final String errorCode;
}

/// Isolated-world file metadata only. Kept identical to the Linux fence.
const browserUploadFactsFunction = r'''function(){
  const el=this;
  if(!el.isConnected || el.ownerDocument!==document || el.localName!=='input' || el.type!=='file' || el.disabled || el.webkitdirectory)return null;
  if(location.protocol!=='http:' && location.protocol!=='https:')return null;
  const form=el.form;
  return {origin:location.origin,url:location.href,accept:el.accept,multiple:el.multiple,
    signature:JSON.stringify([el.id,el.name,el.type,el.accept,el.multiple,
      el.getAttribute('aria-label'),el.getAttribute('aria-labelledby'),
      Array.from(el.labels||[]).map(label=>label.textContent),
      form?.action,form?.method,form?.enctype]),
    files:Array.from(el.files||[]).map(file=>({name:file.name,size:file.size}))};
}''';

bool browserUploadAccepts(String accept, BrowserUploadFile file) {
  final choices = accept
      .split(',')
      .map((x) => x.trim().toLowerCase())
      .where((x) => x.isNotEmpty)
      .toList();
  return choices.isEmpty ||
      choices.any(
        (value) => value.startsWith('.')
            ? file.name.toLowerCase().endsWith(value)
            : value.endsWith('/*')
            ? file.mime.startsWith(value.substring(0, value.length - 1))
            : value == file.mime,
      );
}

/// WebView2's single CDP attempt. Windows still needs device qualification.
class BrowserCdpUploadTransport {
  const BrowserCdpUploadTransport({
    required this.transport,
    required this.resolve,
    required this.isCurrent,
    required this.settlement,
    this.directory,
  });
  final BrowserCdpTransport transport;
  final Future<({String objectId, Map<String, Object?> binding})> Function()
  resolve;
  final bool Function() isCurrent;
  final Future<Object?>? Function() settlement;
  final Future<Directory> Function()? directory;
  static final cleanupDebt = <String>{};

  Future<Map<String, Object?>> assign({
    required Map<String, Object?> expected,
    required BrowserUploadFile file,
  }) async {
    Map<String, Object?> result(String code) => {
      'ok': code == 'OK',
      'code': code,
      'assigned': code == 'OK',
      'unknown': code == 'TIMEOUT',
    };
    // DOM.setFileInputFiles uses the path's basename as File.name. Keep the
    // approved name, but refuse Windows-invalid or overlong leaves before I/O.
    // Production Windows upload remains blocked pending device qualification.
    if (utf8.encode(file.name).length > 255 ||
        RegExp(r'[<>:"|?*]').hasMatch(file.name) ||
        file.name.endsWith('.') ||
        file.name.endsWith(' ') ||
        RegExp(
          r'^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)',
          caseSensitive: false,
        ).hasMatch(file.name)) {
      return result('INVALID');
    }
    Directory? scratch;
    var dispatched = false;
    try {
      if (!isCurrent() || cleanupDebt.isNotEmpty) {
        return result('UPLOAD_CHANGED');
      }
      final root =
          await (directory?.call() ?? getApplicationSupportDirectory());
      scratch = await root.createTemp('browser-upload-');
      cleanupDebt.add(scratch.path);
      if (!Platform.isWindows) {
        final mode = await Process.run('chmod', ['700', scratch.path]);
        if (mode.exitCode != 0) return result('UPLOAD_CHANGED');
      }
      final staged = File('${scratch.path}/${file.name}');
      await staged.create();
      if (!Platform.isWindows) {
        final mode = await Process.run('chmod', ['600', staged.path]);
        if (mode.exitCode != 0) return result('UPLOAD_CHANGED');
      }
      await staged.writeAsBytes(file.bytes, flush: true);
      final exact = await resolve();
      if (!isCurrent() ||
          jsonEncode(exact.binding) != jsonEncode(expected) ||
          !browserUploadAccepts(expected['accept'] as String? ?? '', file)) {
        return result('UPLOAD_CHANGED');
      }
      dispatched = true;
      await transport('DOM.setFileInputFiles', {
        'objectId': exact.objectId,
        'files': [staged.path],
      });
      if (!isCurrent()) return result('TIMEOUT');
      final raw = await transport('Runtime.callFunctionOn', {
        'objectId': exact.objectId,
        'functionDeclaration': browserUploadFactsFunction,
        'returnByValue': true,
      });
      final reply = raw is Map ? raw['result'] : null;
      final value = reply is Map ? reply['value'] : null;
      final files = value is Map ? value['files'] : null;
      if (!isCurrent() ||
          files is! List ||
          files.length != 1 ||
          files.single is! Map ||
          (files.single as Map)['name'] != file.name ||
          (files.single as Map)['size'] != file.bytes.length) {
        return result('TIMEOUT');
      }
      return result('OK');
      // log-hygiene: ignore The result reports refusal or UNKNOWN, never retries.
    } on Object catch (error) {
      if (error is BrowserUploadException && !dispatched) {
        return result('UPLOAD_CHANGED');
      }
      return result(dispatched ? 'TIMEOUT' : 'UPLOAD_CHANGED');
    } finally {
      if (scratch != null) {
        final exact = scratch;
        Future<void> cleanup() async {
          try {
            await exact.delete(recursive: true);
            cleanupDebt.remove(exact.path);
          } on Object catch (error) {
            AppLogger.instance.event(
              LogEvents.agentBrowserNativeBindingDegraded,
              fields: {
                'stage': LogValue.token('upload_temp_cleanup'),
                'errorRuntimeType': LogValue.errorType(error),
              },
            );
          }
        }

        final pending = settlement();
        if (pending == null) {
          await cleanup();
        } else {
          // Do not erase the source while the original CDP call can still read it.
          unawaited(
            pending.then(
              (_) => cleanup(),
              onError: (Object error, StackTrace stack) {
                AppLogger.instance.event(
                  error is TimeoutException
                      ? LogEvents.agentBrowserObservationTimedOut
                      : LogEvents.agentBrowserObservationDegraded,
                  fields: asyncFailureFields(
                    error,
                    source: 'browser_upload_transport',
                    operation: 'assign',
                    category: 'agent',
                  ),
                );
                return cleanup();
              },
            ),
          );
        }
      }
    }
  }
}

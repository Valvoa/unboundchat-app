// SPDX-License-Identifier: MIT
// Explicit per-task controlled boundaries; no live DNS/provider/parity claim.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import '../research_native/research_native_fixture.dart';
import '../research_native/captured_browser_fixture.dart';
import 'evaluation_full_surface_profile.dart';
import 'evaluation_native_full_surface_bindings.dart';
import 'evaluation_seed_sources.dart';
import 'evaluation_task.dart';

const nativeTaskBoundaryProtocol = 'owned_native_task_boundaries_v1';
const _channel = MethodChannel('dexterous.com/flutter/local_notifications');
const _browserFiles = capturedBrowserBootstrapFiles;

class _ConsentMemory implements AiTransferConsentPersistence {
  final _values = <String, String>{};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }
}

class EvaluationNativeTaskBoundaryPreparationFailure implements Exception {
  EvaluationNativeTaskBoundaryPreparationFailure(this.cause, this.retire);
  final EvaluationSurfacePreparationFailure cause;
  final Future<void> Function() retire;
  @override
  String toString() => 'native_task_boundary_preparation_retained';
}

/// Keeps restoration and native resources owned when actual retirement fails.
class EvaluationNativeTaskBoundary {
  EvaluationNativeTaskBoundary._(
    this.owner,
    this.bindings,
    this.receipt,
    this._restore,
  );
  final EvaluationFullSurfaceOwner owner;
  final EvaluationNativeFullSurfaceBindings bindings;
  final Map<String, Object?> receipt;
  final Future<void> Function() _restore;
  bool _restored = false;

  Future<void> restoreAfterRetirement() async {
    if (!owner.isRetired) {
      throw StateError('native_task_boundary_owner_retained');
    }
    if (!_restored) {
      await _restore();
      _restored = true;
    }
  }

  static bool _active = false;

  static Future<EvaluationNativeTaskBoundary> prepare({
    required EvaluationTask task,
    required File manifest,
  }) async {
    if (_active) {
      throw StateError('native_task_boundary_already_owned');
    }
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$').hasMatch(task.id)) {
      throw const FormatException('native_task_boundary_task_identity');
    }
    final expected = task.qualification['native_surface_boundary_sha256'];
    if (expected is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected) ||
        await manifest.length() > 65536) {
      throw const FormatException('native_task_boundary_declaration');
    }
    final encoded = await manifest.readAsBytes();
    if (sha256.convert(encoded).toString() != expected) {
      throw const FormatException('native_task_boundary_hash');
    }
    final value = jsonDecode(utf8.decode(encoded));
    const keys = {
      'version',
      'protocol',
      'task_id',
      'browser_fixture_root',
      'browser_file_sha256',
      'browser_urls',
      'url_capture_routes',
      'runtime_platform',
      'own_auxiliary_scope',
      'approve_own_auxiliary_scope',
    };
    if (value is! Map ||
        value.keys.toSet().difference(keys).isNotEmpty ||
        value.length != keys.length ||
        value['version'] is! int ||
        value['version'] != 1 ||
        value['protocol'] != nativeTaskBoundaryProtocol ||
        value['task_id'] != task.id ||
        value['runtime_platform'] != defaultTargetPlatform.name ||
        value['approve_own_auxiliary_scope'] is! bool) {
      throw const FormatException('native_task_boundary_manifest');
    }
    final fixturePath = value['browser_fixture_root'];
    final pins = value['browser_file_sha256'];
    final allowed = value['browser_urls'];
    final urlRows = value['url_capture_routes'];
    if (fixturePath is! String ||
        !fixturePath.startsWith('/') ||
        pins is! Map ||
        pins.keys.toSet().difference(_browserFiles).isNotEmpty ||
        pins.length != _browserFiles.length ||
        allowed is! List ||
        allowed.any((u) => u is! String) ||
        allowed.toSet().length != allowed.length ||
        urlRows is! List) {
      throw const FormatException('native_task_boundary_browser');
    }
    final fixture = Directory(fixturePath);
    for (final name in _browserFiles) {
      final file = File('${fixture.path}/$name');
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          pins[name] is! String ||
          sha256.convert(await file.readAsBytes()).toString() != pins[name]) {
        throw const FormatException('native_task_boundary_browser_pin');
      }
    }
    final browserRoute =
        jsonDecode(await File('${fixture.path}/route.json').readAsString())
            as Map;
    final captured = await File('${fixture.path}/captured.html').readAsBytes();
    if (captured.length != browserRoute['bytes'] ||
        sha256.convert(captured).toString() != browserRoute['sha256']) {
      throw const FormatException('native_task_boundary_capture');
    }
    final seeds = validateEvaluationSeedSources(task.json);
    final routes =
        <
          String,
          ({List<int> bytes, int status, Map<String, String> headers})
        >{};
    for (final row in task.maps('source_routes')) {
      final url = row['url'];
      if (url is! String || routes.containsKey(url)) {
        throw const FormatException('native_task_boundary_source');
      }
      final source = row['seed_path'] is String
          ? seeds[row['seed_path']]
          : null;
      final body =
          source?.bytes ??
          (row['body'] is String
              ? utf8.encode(row['body'] as String)
              : base64Decode(row['body_base64'] as String));
      final headers = <String, String>{
        for (final e
            in (row['headers'] as Map? ??
                    {'content-type': source?.mimeType ?? 'text/html'})
                .entries)
          e.key.toString().toLowerCase(): e.value.toString(),
      };
      final status = row['status'] ?? 200;
      if (status is! int ||
          status < 100 ||
          status > 599 ||
          body.length > 8 * 1024 * 1024) {
        throw const FormatException('native_task_boundary_source');
      }
      routes[url] = (
        bytes: List.unmodifiable(body),
        status: status,
        headers: Map.unmodifiable(headers),
      );
    }
    final captures = <String>{};
    for (final raw in urlRows) {
      if (raw is! Map ||
          raw.keys.toSet().difference({
            'url',
            'sha256',
            'bytes',
            'status',
            'content_type',
          }).isNotEmpty ||
          raw.length != 5 ||
          raw['url'] is! String ||
          !captures.add(raw['url'] as String)) {
        throw const FormatException('native_task_boundary_url_capture');
      }
      final row = routes[raw['url']];
      if (row == null ||
          raw['sha256'] != sha256.convert(row.bytes).toString() ||
          raw['bytes'] is! int ||
          raw['bytes'] != row.bytes.length ||
          raw['status'] is! int ||
          raw['status'] != row.status ||
          raw['content_type'] != row.headers['content-type']) {
        throw const FormatException('native_task_boundary_url_source_join');
      }
    }
    final browserUrls = allowed.cast<String>().toSet();
    for (final url in browserUrls) {
      final source = routes[url];
      if (url != browserRoute['url'] ||
          source == null ||
          sha256.convert(source.bytes).toString() != browserRoute['sha256'] ||
          source.status != browserRoute['status'] ||
          source.headers['content-type'] !=
              (browserRoute['headers'] as Map)['content-type']) {
        throw const FormatException('native_task_boundary_browser_source_join');
      }
    }
    final scopeJson = value['own_auxiliary_scope'];
    if (scopeJson is! Map) {
      throw const FormatException('native_task_boundary_consent');
    }
    final ownScope = AiTransferConsentScope.fromJson(
      scopeJson.cast<String, Object?>(),
    );
    if (ownScope.purpose != AiTransferPurpose.ocr ||
        !ownScope.data.containsAll({
          AiTransferData.text,
          AiTransferData.instructions,
          AiTransferData.image,
        })) {
      throw const FormatException('native_task_boundary_consent');
    }

    FlutterLocalNotificationsPlatform? previousPlatform;
    FlutterLocalNotificationsPlatform? installedPlatform;
    Future<Object?> notificationHandler(MethodCall call) async {
      if (call.method == 'initialize') {
        return true;
      }
      if (call.method == 'show') {
        return null;
      }
      throw StateError('native_task_notification_boundary_unqualified_method');
    }

    var installed = false;
    var restored = false;
    Future<void> restore() async {
      if (restored) {
        return;
      }
      if (installed) {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        if (messenger.checkMockMessageHandler(
          _channel.name,
          notificationHandler,
        )) {
          messenger.setMockMethodCallHandler(_channel, null);
        }
        if (previousPlatform != null &&
            identical(
              FlutterLocalNotificationsPlatform.instance,
              installedPlatform,
            )) {
          FlutterLocalNotificationsPlatform.instance = previousPlatform!;
        }
      }
      restored = true;
      _active = false;
    }

    AiTransferConsentService? consent;
    EvaluationFullSurfaceOwner? owner;
    HttpServer? server;
    StreamSubscription<HttpRequest>? listener;
    final requests = <Map<String, Object?>>[];
    final handlers = <Future<void>>{};
    final handlerFailures = <Object>[];
    _active = true;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      final httpCaptures = captures
          .where((u) => Uri.parse(u).scheme == 'http')
          .toSet();
      final byPath = <String, String>{};
      Future<void> serve(HttpRequest request) async {
        final key =
            '${request.headers.value(HttpHeaders.hostHeader)}${request.uri}';
        final url = byPath[key];
        final row = routes[url];
        if (url == null ||
            row == null ||
            !{'GET', 'HEAD'}.contains(request.method)) {
          request.response.statusCode = 403;
          await request.response.close();
          return;
        }
        request.response.statusCode = row.status;
        for (final header in row.headers.entries) {
          request.response.headers.set(header.key, header.value);
        }
        final body = request.method == 'HEAD' ? <int>[] : row.bytes;
        request.response.add(body);
        await request.response.close();
        requests.add({
          'url': url,
          'method': request.method,
          'bytes': body.length,
          'sha256': sha256.convert(body).toString(),
        });
      }

      listener = server.listen((request) {
        final operation = serve(request).catchError((Object error) {
          handlerFailures.add(error);
        });
        handlers.add(operation);
      });
      for (final url in httpCaptures) {
        final uri = Uri.parse(url);
        final host = uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
        final key =
            '$host${uri.path.isEmpty ? '/' : uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
        if (byPath.containsKey(key)) {
          throw const FormatException('native_task_boundary_http_alias');
        }
        byPath[key] = url;
      }
      final publicHosts = routes.keys.map((u) => Uri.parse(u).host).toSet();
      final transport = PublicUrlFetchTransport(
        lookup: (host) async {
          if (!publicHosts.contains(host)) {
            throw const SocketException('No declared captured host');
          }
          return [InternetAddress('93.184.216.34')];
        },
        socketConnector: (uri, address, requestedPort) async {
          if (!httpCaptures.contains(uri.toString()) ||
              address.address != '93.184.216.34') {
            throw const SocketException(
              'Declared URL replay unavailable; no live network',
            );
          }
          return Socket.connect(InternetAddress.loopbackIPv4, port);
        },
      );
      late EvaluationNativeFullSurfaceBindings bindings;
      bindings = EvaluationNativeFullSurfaceBindings(
        browserPaths: capturedBrowserPaths(fixture),
        browserOwnerDirectory: Directory(
          '${fixture.path}/browser-native-owners',
        ),
        browserProfileDirectory: '${fixture.path}/owned-task-${task.id}',
        browserHostLookup: (host) async {
          if (!browserUrls.map((u) => Uri.parse(u).host).contains(host)) {
            throw const SocketException(
              'Browser HTTP route not qualified for this task',
            );
          }
          return [InternetAddress('93.184.216.34')];
        },
        visionUrlTransport: transport,
        codeSandbox: () => owner!.codeSandbox,
        admissionFactory: (d) {
          final service = AiTransferConsentService(
            identity: d.db.localDataIdentity,
            store: AiTransferConsentStore(_ConsentMemory()),
            identityIsCurrent: () => !restored,
          )..configure(ownScope.configurationGeneration);
          consent = service;
          return AiTransferClientAdmission(
            service: service,
            authorityIsCurrent: () async => !restored,
          );
        },
        ownScope: ownScope,
      );
      final components = [
        for (final component in bindings.components)
          EvaluationSurfaceComponent(
            name: component.name,
            executors: component.executors,
            disclosure: component.disclosure,
            compose: (graph, register) async {
              await component.compose(graph, register);
              if (component.name == 'ocr_ui') {
                register(() async {
                  consent!.close();
                });
                if (value['approve_own_auxiliary_scope'] == true &&
                    !await consent!.approve(consent!.beginReview(ownScope))) {
                  throw StateError('native_task_boundary_consent_changed');
                }
              }
            },
          ),
      ];
      owner = await EvaluationFullSurfaceOwner.prepare(
        platformBoundary: (register) async {
          Future<void> retire() async {
            await listener?.cancel();
            await server?.close(force: true);
            await Future.wait(handlers);
            if (handlerFailures.isNotEmpty) {
              throw StateError('native_task_http_handler_failure');
            }
          }

          register(retire);
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          // Global notification test boundary changes occur only under the
          // existing native surface lease, before real plugin initialization.
          try {
            previousPlatform = FlutterLocalNotificationsPlatform.instance;
          } on Error catch (error) {
            if (!error.toString().startsWith('LateInitializationError:')) {
              rethrow;
            }
          }
          installed = true;
          AndroidFlutterLocalNotificationsPlugin.registerWith();
          installedPlatform = FlutterLocalNotificationsPlatform.instance;
          messenger.setMockMethodCallHandler(_channel, notificationHandler);
          final plugin = FlutterLocalNotificationsPlugin();
          await plugin.initialize(
            settings: const InitializationSettings(
              android: AndroidInitializationSettings('@mipmap/ic_launcher'),
            ),
          );
          return (
            notifications: plugin,
            notificationPlatform: TargetPlatform.android,
            retire: retire,
          );
        },
        sandboxBoundary: (register) async {
          final native = await ResearchNativeFixture.create();
          final retire = native.close;
          register(retire);
          return (sandbox: await native.nativeBodySandbox(), retire: retire);
        },
        transferAdmission: () => bindings.transferAdmission,
        clock: DateTime.now,
        runtimePlatform: defaultTargetPlatform,
        components: components,
      );
      final receipt = <String, Object?>{
        'protocol': nativeTaskBoundaryProtocol,
        'task_id': task.id,
        'manifest_sha256': expected,
        'browser_urls': browserUrls.toList(),
        'unsupported_browser_task_urls': routes.keys
            .where((u) => !browserUrls.contains(u))
            .toList(),
        'url_capture_supported_http': httpCaptures.toList(),
        'url_capture_unsupported_task_urls': routes.keys
            .where((u) => !httpCaptures.contains(u))
            .toList(),
        'url_requests': requests,
        'native_owned_root': owner.root.path,
        'own_auxiliary_scope_approved': value['approve_own_auxiliary_scope'],
        'scope':
            'bounded setup-only fixture intersection; no research or framework parity',
        'tls_and_live_dns': 'not_qualified',
        'runtime':
            'Android controlled notification channel; Linux native body/browser',
      };
      return EvaluationNativeTaskBoundary._(owner, bindings, receipt, restore);
    } catch (error, stack) {
      if (error is EvaluationSurfacePreparationFailure) {
        throw EvaluationNativeTaskBoundaryPreparationFailure(error, () async {
          await error.retire();
          await restore();
        });
      }
      if (owner != null && !owner.isRetired) rethrow;
      await listener?.cancel();
      await server?.close(force: true);
      await Future.wait(handlers);
      consent?.close();
      await restore();
      Error.throwWithStackTrace(error, stack);
    }
  }
}

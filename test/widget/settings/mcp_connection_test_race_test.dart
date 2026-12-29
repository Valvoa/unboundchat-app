// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/connectors/data/mcp_server_repository.dart';
import 'package:unboundchat/features/settings/presentation/screens/mcp_servers_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/test_app.dart';

final class _Secure extends SecureStorageService {
  bool failWrites = false;
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (failWrites) throw StateError('private-canary');
    values[key] = value;
  }
}

final class _Headers extends Mock implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  void forEach(void Function(String, List<String>) action) =>
      action('content-type', ['application/json']);
}

final class _Response extends Mock implements HttpClientResponse {
  _Response(this.body);
  final Map<String, dynamic> body;
  @override
  HttpHeaders get headers => _Headers();
  @override
  int get statusCode => 200;
  @override
  bool get isRedirect => false;
  @override
  List<RedirectInfo> get redirects => [];
  @override
  String get reasonPhrase => 'OK';
  @override
  Stream<R> cast<R>() =>
      Stream<List<int>>.value(utf8.encode(jsonEncode(body))).cast<R>();
}

final class _Request extends Mock implements HttpClientRequest {
  _Request(this.respond);
  final Future<HttpClientResponse> Function(Map<String, dynamic>) respond;
  final _body = <int>[];
  @override
  HttpHeaders get headers => _Headers();
  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      _body.addAll(chunk);
    }
  }

  @override
  Future<HttpClientResponse> close() =>
      respond(jsonDecode(utf8.decode(_body)) as Map<String, dynamic>);
}

// Keep the real repository and MCP parser; delay only the HTTP response so
// widget scheduling stays deterministic without native sockets in FakeAsync.
final class _Http extends Mock implements HttpClient {
  final requested = Completer<void>();
  final release = Completer<void>();
  final closed = Completer<void>();
  @override
  void close({bool force = false}) {
    if (!closed.isCompleted) closed.complete();
  }

  bool failProbe = false;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _Request((rpc) async {
        if (rpc['method'] == 'tools/list') {
          requested.complete();
          await release.future;
        }
        return _Response({
          'jsonrpc': '2.0',
          'id': rpc['id'],
          if (rpc['method'] == 'tools/list' && failProbe)
            'error': {'code': -32603, 'message': 'private-canary'}
          else
            'result': rpc['method'] == 'initialize'
                ? {
                    'protocolVersion': '2025-06-18',
                    'capabilities': {},
                    'serverInfo': {'name': 'Test', 'version': '1'},
                  }
                : {
                    'tools': [
                      {
                        'name': 'shared_tool',
                        'inputSchema': {'type': 'object'},
                        'annotations': {
                          'readOnlyHint': true,
                          'destructiveHint': false,
                        },
                      },
                    ],
                  },
        });
      });
}

final class _HttpOverrides extends HttpOverrides {
  _HttpOverrides(this.client);
  final HttpClient client;
  @override
  HttpClient createHttpClient(SecurityContext? context) => client;
}

void main() {
  for (final edit in [
    'url',
    'token',
    'url_round_trip',
    'token_round_trip',
    'name',
    'none',
    'untested',
    'stale_error',
    'error',
    'save_error',
    'dismiss_back',
    'dismiss_drag',
    'dismiss_error',
  ]) {
    testWidgets(
      'connection test binds its catalogue to input generation: $edit',
      (tester) async {
        if (edit.startsWith('dismiss_')) {
          PlatformUI.debugIsDesktopOverride = false;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        }
        late _Http http;
        await tester.runAsync(() async {
          // These futures must belong to the same real zone as the HTTP
          // pipeline; a FakeAsync completer cannot wake a real-zone waiter.
          http = _Http()..failProbe = edit.endsWith('error');
        });
        final previousOverrides = HttpOverrides.current;
        HttpOverrides.global = _HttpOverrides(http);
        addTearDown(() => HttpOverrides.global = previousOverrides);
        addTearDown(() async {
          if (!http.release.isCompleted) http.release.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        });
        await initTestPreferences();
        final secure = _Secure()..failWrites = edit == 'save_error';
        final repo = McpServerRepository(
          Future.value(await SharedPreferences.getInstance()),
          secure,
          const LocalDataIdentity.guest(),
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        const originalUrl = 'https://private-canary.example/a';
        await tester.pumpWidget(
          createTestApp(
            overrides: [mcpServerRepositoryProvider.overrideWithValue(repo)],
            child: const McpServersSettingsScreen(),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Add MCP server'));
        await tester.pumpAndSettle();
        final fields = find.byType(TextField);
        await tester.enterText(fields.at(0), 'Server');
        await tester.enterText(fields.at(1), originalUrl);
        await tester.enterText(fields.at(2), 'private-canary-a');
        await tester.pump();
        if (edit != 'untested' && edit != 'save_error') {
          // Invoke the actual form callback in a real async zone: Dio's
          // streamed response parsing must run outside FakeAsync.
          await tester.runAsync(() async {
            tester
                .widget<AppDialogButton>(
                  find.widgetWithText(AppDialogButton, 'Test connection'),
                )
                .onPressed!();
            await http.requested.future.timeout(const Duration(seconds: 5));
          });
          await tester.pump();
          if (edit.startsWith('dismiss_')) {
            if (edit == 'dismiss_drag') {
              await tester.drag(find.byType(BottomSheet), const Offset(0, 800));
            } else {
              await tester.binding.handlePopRoute();
            }
            await tester.pumpAndSettle();
            expect(find.byType(TextField), findsNothing);
            await tester.runAsync(() async {
              http.release.complete();
              await http.closed.future.timeout(const Duration(seconds: 5));
              await Future<void>.delayed(Duration.zero);
            });
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            expect(await repo.listServers(), isEmpty);
            expect(
              logs,
              contains(
                allOf(
                  contains('event=ui.guarded_action.observed'),
                  contains('entityKind=mcp_connection_test'),
                  contains('state=stale'),
                ),
              ),
            );
            expect(logs.join('\n'), isNot(contains('private-canary')));
            return;
          }
          if (edit.startsWith('url') || edit == 'stale_error') {
            await tester.enterText(
              fields.at(1),
              'https://private-canary.example/b',
            );
            if (edit.endsWith('round_trip')) {
              await tester.enterText(fields.at(1), originalUrl);
            }
          } else if (edit.startsWith('token')) {
            await tester.enterText(fields.at(2), 'private-canary-b');
            if (edit.endsWith('round_trip')) {
              await tester.enterText(fields.at(2), 'private-canary-a');
            }
          } else if (edit == 'name') {
            await tester.enterText(fields.at(0), 'Renamed');
          }
          await tester.runAsync(() async {
            http.release.complete();
            await http.closed.future.timeout(const Duration(seconds: 5));
            await Future<void>.delayed(Duration.zero);
          });
          await tester.pumpAndSettle();
          expect(find.byType(CircularProgressIndicator), findsNothing);
        }
        final accepts = edit == 'none' || edit == 'name';
        final hasTestFeedback = find
            .textContaining('Tools: 1')
            .evaluate()
            .isNotEmpty;
        await tester.tap(find.text('Save'));
        await tester.idle();
        if (edit == 'save_error') {
          await tester.pump();
          expect(await repo.listServers(), isEmpty);
          expect(find.text('Could not save the MCP server.'), findsOneWidget);
          expect(
            logs,
            contains(
              allOf(
                contains('event=ui.guarded_action.failed'),
                contains('entityKind=mcp_server_save'),
                contains('errorRuntimeType=StateError'),
                contains('errorCode=operation_invalid_state'),
              ),
            ),
          );
          expect(logs.join('\n'), isNot(contains('private-canary')));
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          return;
        }
        final saved = (await repo.listServers()).single;
        expect(saved.cachedTools, accepts ? hasLength(1) : isEmpty);
        expect(saved.toolsFetchedAt, accepts ? isNotNull : isNull);
        expect(
          saved.url.path,
          edit == 'url' || edit == 'stale_error' ? '/b' : '/a',
        );
        expect(
          await repo.bearerToken(saved.id),
          edit == 'token' ? 'private-canary-b' : 'private-canary-a',
        );
        if (accepts) {
          expect(saved.cachedTools.single.readOnlyHint, isTrue);
        }
        expect(hasTestFeedback, accepts);
        if (!accepts && edit != 'untested' && edit != 'error') {
          expect(
            logs,
            contains(
              allOf(
                contains('event=ui.guarded_action.observed'),
                contains('entityKind=mcp_connection_test'),
                contains('state=stale'),
              ),
            ),
          );
        }
        if (edit.endsWith('error')) {
          expect(
            logs,
            contains(
              allOf(
                contains('event=api.mcp_connection_test.degraded'),
                contains('errorCode=mcp_protocol_error'),
              ),
            ),
          );
        }
        expect(logs.join('\n'), isNot(contains('private-canary')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }
}

// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/cloud_http.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import 'provider_fixtures.dart';

void main() {
  const token = 'byoc_private_token_canary';
  const serverName = 'private-server-canary';
  const ip = '192.0.2.123';
  const price = '9173.42';
  const binding = 'gw-private-binding-canary';
  const privateBody = {
    'name': serverName,
    'ip': ip,
    'price': price,
    'secret': token,
  };

  for (final transport in ['cloud', 'mailbox']) {
    for (final outcome in ['transport_error', 'http_rejection']) {
      test('$transport $outcome diagnostics contain no private data', () async {
        final lines = <String>[];
        final breadcrumbs = <Map<String, Object?>>[];
        final logger = AppLogger.instance;
        logger.installSessionSink(lines.add);
        logger.installBreadcrumbSink((event, {category, type, data}) {
          breadcrumbs.add({
            'event': event,
            'category': category,
            'type': type,
            'data': data,
          });
        });
        ApiLoggingInterceptor.debugForceAttach = true;
        addTearDown(() {
          ApiLoggingInterceptor.debugForceAttach = false;
          logger.clearSessionSink();
          logger.clearBreadcrumbSink();
        });
        final adapter = FixtureAdapter((request) {
          expect(
            request.headers['Authorization'] ??
                request.headers['authorization'],
            'Bearer $token',
          );
          if (outcome == 'transport_error') {
            throw DioException(
              requestOptions: request,
              type: DioExceptionType.connectionError,
              message: '$privateBody',
              error: StateError('$privateBody'),
            );
          }
          return reply(privateBody, status: 503);
        });
        if (transport == 'cloud') {
          final client = CloudHttp('https://$ip', adapter: adapter);
          addTearDown(client.close);
          await expectLater(
            client.request(
              token,
              'POST',
              '/servers/$serverName',
              data: privateBody,
              query: {'price': price},
            ),
            throwsA(isA<ByocException>()),
          );
        } else {
          final mailbox = ByocBootMailbox(() async => token, adapter: adapter);
          addTearDown(mailbox.retire);
          await expectLater(
            mailbox.request(
              'wss://$serverName.example/e2e/v1',
              binding,
              'grant',
              privateBody,
            ),
            throwsA(isA<ByocException>()),
          );
        }

        // Cloud HTTP rejections are mapped by its caller, without Dio errors.
        final dioReportsFailure =
            transport == 'mailbox' || outcome == 'transport_error';
        final events = lines.where(
          (line) => line.contains('event=${LogEvents.apiProviderFailed.id}'),
        );
        expect(events, hasLength(dioReportsFailure ? 1 : 0));
        if (dioReportsFailure) {
          expect(events.single, contains('host=user_configured'));
          expect(events.single, contains('path=endpoint_other'));
          expect(events.single, contains('errorType='));
          expect(
            breadcrumbs.where((entry) => entry['category'] == 'http'),
            hasLength(1),
          );
        }
        final output = '${lines.join('\n')}\n$breadcrumbs';
        for (final value in [
          token,
          'authorization',
          'bearer',
          ip,
          serverName,
          price,
          binding,
        ]) {
          expect(output.toLowerCase(), isNot(contains(value)));
        }
      });
    }
  }
}

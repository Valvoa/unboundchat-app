// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unboundchat/core/config/supabase_public_key.dart';

void main() {
  const legacy = 'fake-header.fake-legacy-payload.fake-signature';
  const publishable = 'sb_publishable_fake_test_key';
  const userJwt = 'fake-header.fake-user-payload.fake-signature';

  for (final value in [legacy, publishable]) {
    final key = SupabasePublicKey(value);
    test(
      'classifies fake ${key.isPublishable ? "publishable" : "legacy"} key',
      () {
        expect(key.isPublishable, value == publishable);
      },
    );
    for (final deletion in [false, true]) {
      test('headers for $value with deletion=$deletion', () {
        expect(
          key.headers(legacyApikey: deletion),
          value == legacy
              ? {
                  if (deletion) 'apikey': legacy,
                  'Authorization': 'Bearer $legacy',
                }
              : {'apikey': publishable},
        );
        expect(key.headers(legacyApikey: deletion, userJwt: userJwt), {
          if (deletion || value == publishable) 'apikey': value,
          'Authorization': 'Bearer $userJwt',
        });
      });
    }
    for (final bearer in [
      null,
      value,
      userJwt,
      'sb_publishable_fake_other_key',
    ]) {
      test('SDK boundary for $value and bearer=$bearer', () async {
        final inner = MockClient((request) async {
          expect(request.headers['apikey'], value);
          expect(
            request.headers['authorization'],
            value == publishable && bearer == value
                ? null
                : bearer == null
                ? null
                : 'Bearer $bearer',
          );
          expect(request.headers['x-fixture'], 'preserved');
          expect(request.body, 'fake-body');
          return http.Response('ok', 200);
        });
        final client = SupabasePublicKeyClient(key, inner);
        addTearDown(client.close);
        await client.post(
          Uri.parse('http://localhost/rest/v1/fixture'),
          headers: {
            'apikey': value,
            if (bearer != null) 'aUtHoRiZaTiOn': 'Bearer $bearer',
            'x-fixture': 'preserved',
          },
          body: 'fake-body',
        );
      });
    }
  }
}

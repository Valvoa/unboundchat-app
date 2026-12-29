// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';

import 'provider_fixtures.dart';

void main() {
  test(
    'Hetzner catalog preserves region, gross quotes and pricing currency',
    () async {
      final adapter = hetznerCatalog(hetznerServerType());
      final client = HetznerCloudClient(adapter: adapter);
      addTearDown(client.close);
      expect((await client.listLocations('token')).single.id, 'fsn1');
      final size = (await client.listServerTypes('token')).single;
      expect(size.id, 'cx23');
      expect(size.available, isTrue);
      expect(size.memoryGb, 4);
      expect(size.cores, 2);
      expect(size.locations, ['fsn1']);
      expect(size.prices.single.hourly, '0.00714');
      expect(size.prices.single.monthly, '4.1531');
      expect(size.prices.single.monthlyIpv4, '0.5');
      expect(size.prices.single.currency, 'USD');
      expect(size.prices.single.location, 'fsn1');
      expect((await client.listImages('token')).single.id, '67794396');
      expect(adapter.requests.last.queryParameters['type'], 'system');
      expect(adapter.requests.last.queryParameters['architecture'], 'x86');
    },
  );

  test(
    'Hetzner retirement follows deprecation, not the removed flag',
    () async {
      const retired = {
        'announced': '2026-01-01T00:00:00Z',
        'unavailable_after': '2026-12-31T23:59:59Z',
      };
      final cases = <String, void Function(Map<String, dynamic>)>{
        'type deprecation': (row) => row['deprecation'] = retired,
        'every location deprecated': (row) {
          for (final location in row['locations'] as List) {
            (location as Map)['deprecation'] = retired;
          }
        },
        'legacy deprecated flag': (row) => row['deprecated'] = true,
      };
      for (final entry in cases.entries) {
        final row = hetznerServerType();
        entry.value(row);
        final client = HetznerCloudClient(adapter: hetznerCatalog(row));
        addTearDown(client.close);
        final size = (await client.listServerTypes('token')).single;
        expect(size.available, isFalse, reason: entry.key);
      }
    },
  );

  test(
    'DO catalog includes availability, compatible regions and USD costs',
    () async {
      // https://docs.digitalocean.com/products/droplets/reference/api/
      final adapter = FixtureAdapter(
        (request) => reply(switch (request.uri.path) {
          '/v2/regions' => {
            'regions': [
              {'name': 'New York 3', 'slug': 'nyc3', 'available': true},
              {'name': 'New York 1', 'slug': 'nyc1', 'available': false},
            ],
          },
          '/v2/sizes' => {
            'sizes': [
              {
                'slug': 's-1vcpu-1gb',
                'vcpus': 1,
                'memory': 1024,
                'available': true,
                'regions': ['nyc3'],
                'price_hourly': 0.00893,
                'price_monthly': 6.0,
              },
            ],
          },
          '/v2/images' => {
            'images': [
              {
                'id': 123,
                'name': '24.04 (LTS) x64',
                'slug': 'ubuntu-24-04-x64',
                'status': 'available',
              },
              {
                'id': 124,
                'name': 'Debian',
                'slug': 'debian-13-x64',
                'status': 'available',
              },
            ],
          },
          _ => throw StateError('unexpected catalog request'),
        }),
      );
      final client = DigitalOceanClient(adapter: adapter);
      addTearDown(client.close);
      final regions = await client.listLocations('token');
      expect(regions[0].available, isTrue);
      expect(regions[1].available, isFalse);
      final size = (await client.listServerTypes('token')).single;
      expect(size.memoryGb, 1);
      expect(size.prices.single.hourly, '0.00893');
      expect(size.prices.single.monthly, '6.0');
      expect(size.prices.single.currency, 'USD');
      expect(size.locations, ['nyc3']);
      expect((await client.listImages('token')).single.id, 'ubuntu-24-04-x64');
    },
  );

  test(
    'Hetzner recovery rejects duplicate or permissive firewall matches',
    () async {
      for (final rows in [
        [
          {'id': 1},
          {'id': 2},
        ],
        [
          {
            'id': 1,
            'name': 'unbound-0123456789abcdef',
            'rules': [
              {'direction': 'in', 'port': '22'},
            ],
          },
        ],
      ]) {
        final client = HetznerCloudClient(
          adapter: FixtureAdapter((r) => reply({'firewalls': rows})),
        );
        addTearDown(client.close);
        await expectLater(
          client.findFirewall(
            'token',
            '0123456789abcdef',
          ), // gitleaks:allow (fixture id)
          throwsA(
            isA<ByocException>().having(
              (e) => e.failure,
              'failure',
              ByocFailure.stateConflict,
            ),
          ),
        );
      }
    },
  );
}

// Shaped like the API since 2026-11-02, when Hetzner removed `deprecated`.
// https://docs.hetzner.cloud/changelog
Map<String, dynamic> hetznerServerType() => {
  'id': 22,
  'name': 'cx23',
  'cores': 2,
  'memory': 4,
  'architecture': 'x86',
  'deprecation': null,
  'cpu_type': 'shared',
  'locations': [
    {'name': 'fsn1', 'available': true, 'deprecation': null},
  ],
  'prices': [
    {
      'location': 'fsn1',
      'price_hourly': {'net': '0.006', 'gross': '0.00714'},
      'price_monthly': {'net': '3.49', 'gross': '4.1531'},
    },
  ],
};

// https://docs.hetzner.cloud/reference/cloud#server-types-get-all-server-types
// https://docs.hetzner.cloud/reference/cloud#pricing-get-pricing
FixtureAdapter hetznerCatalog(Map<String, dynamic> serverType) =>
    FixtureAdapter(
      (request) => reply(switch (request.uri.path) {
        '/v1/pricing' => {
          'pricing': {
            'currency': 'USD',
            'vat_rate': '0.000000',
            'primary_ips': [
              {
                'type': 'ipv4',
                'prices': [
                  {
                    'location': 'fsn1',
                    'price_monthly': {'gross': '0.5'},
                  },
                ],
              },
            ],
          },
        },
        '/v1/locations' => {
          'locations': [
            {'id': 1, 'name': 'fsn1', 'description': 'Falkenstein DC Park 1'},
          ],
        },
        '/v1/server_types' => {
          'server_types': [serverType],
        },
        '/v1/images' => {
          'images': [
            {
              'id': 67794396,
              'name': 'ubuntu-24.04',
              'architecture': 'x86',
              'status': 'available',
            },
            {
              'id': 2,
              'name': 'ubuntu-22.04',
              'architecture': 'x86',
              'status': 'available',
            },
          ],
        },
        _ => throw StateError('unexpected catalog request'),
      }),
    );

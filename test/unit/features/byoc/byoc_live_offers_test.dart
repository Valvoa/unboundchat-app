// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/byoc/domain/byoc_setup.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/byoc/hetzner_cloud_client.dart';
import 'package:unboundchat/services/byoc/digital_ocean_client.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';

import '../../services/byoc/provider_fixtures.dart';
import 'fixtures.dart';

Map<String, dynamic> capturedHetzner(String endpoint) {
  final body =
      jsonDecode(
            File(
              'test/fixtures/byoc/hetzner_${endpoint}_2026_10_24.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  // The capture predates 2026-11-02, when Hetzner removed `deprecated` from
  // server types. Serve the current shape; only the legacy case sets it.
  for (final row in (body['server_types'] as List?) ?? const []) {
    (row as Map).remove('deprecated');
  }
  return body;
}

void main() {
  catalogFilteringTests();
  oceanOfferTests();
  test(
    'captured catalog selects cx23 with server and IPv4 gross total',
    () async {
      final fixture = SetupFixture();
      final cloud = HetznerCloudClient(
        adapter: FixtureAdapter(
          (request) => reply(capturedHetzner(request.uri.path.split('/').last)),
        ),
      );
      addTearDown(cloud.close);
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      controller.clients[CloudChoice.hetzner] = cloud;
      // Only the catalog and price are live captures; the image is representative.
      final types = await cloud.listServerTypes('fixture-token');
      fixture.cloud.catalog = types;
      final locations = await cloud.listLocations('fixture-token');
      expect(locations.map((l) => l.id), contains('hel1'));
      // Use real locations/types through the client and a fixed system image.
      controller.clients[CloudChoice.hetzner] = _CatalogCloud(cloud);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('fixture-token', remember: false);
      expect(controller.selected!.size, 'cx23');
      expect(controller.selected!.monthly, closeTo(7.4875, 0.000001));
      expect(controller.selected!.cores, 2);
      expect(controller.selected!.memoryGb, 4);
      expect(controller.selected!.region, 'hel1');
      expect(
        controller.offers.where((o) => o.size == 'cx23').map((o) => o.region),
        ['hel1'],
      );
      expect(
        controller.offers.any((o) => o.region == 'fsn1' && o.size == 'cpx11'),
        isFalse,
      );
    },
  );
}

class _CatalogCloud extends FakeCloud {
  _CatalogCloud(this.cloud);
  final HetznerCloudClient cloud;
  @override
  listLocations(String token) => cloud.listLocations(token);
  @override
  listServerTypes(String token) => cloud.listServerTypes(token);
}

// Change one captured field at a time; no synthetic price or hardware catalog.
void catalogFilteringTests() {
  for (final flag in [
    'legacy_deprecated',
    'deprecation',
    'location_deprecation',
    'missing_ipv4',
  ]) {
    test('catalog excludes $flag', () async {
      final rows = capturedHetzner('server_types');
      final cx23 = (rows['server_types'] as List)
          .cast<Map<String, dynamic>>()
          .singleWhere((r) => r['name'] == 'cx23');
      if (flag == 'legacy_deprecated') cx23['deprecated'] = true;
      if (flag == 'deprecation') {
        cx23['deprecation'] = {'announced': '2026-01-01T00:00:00Z'};
      }
      if (flag == 'location_deprecation') {
        for (final location in (cx23['locations'] as List)) {
          location['deprecation'] = {'announced': '2026-01-01T00:00:00Z'};
        }
      }
      final pricing = capturedHetzner('pricing');
      if (flag == 'missing_ipv4') {
        pricing['pricing']['primary_ips'] = <Object>[];
      }
      final cloud = HetznerCloudClient(
        adapter: FixtureAdapter(
          (request) => reply(switch (request.uri.path.split('/').last) {
            'server_types' => rows,
            'pricing' => pricing,
            _ => capturedHetzner('locations'),
          }),
        ),
      );
      addTearDown(cloud.close);
      final fixture = SetupFixture();
      final controller = fixture.controller();
      controller.clients[CloudChoice.hetzner] = _CatalogCloud(cloud);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.choose(CloudChoice.hetzner);
      await controller.validateToken('fixture-token', remember: false);
      expect(controller.offers.any((o) => o.size == 'cx23'), isFalse);
      // A retired cx23 leaves the rest of the captured catalog offered.
      if (flag != 'missing_ipv4') expect(controller.offers, isNotEmpty);
    });
  }

  test('an empty catalog logs a typed unavailable cause', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = SetupFixture();
    fixture.cloud.catalog = const [];
    final controller = fixture.controller();
    addTearDown(controller.dispose);
    await controller.initialize();
    controller.choose(CloudChoice.hetzner);
    await controller.validateToken('private-token', remember: true);
    expect(controller.failure, SetupProblem.unavailable);
    expect(controller.stage, SetupStage.token);
    expect(controller.offers, isEmpty);
    expect(fixture.tokens.writes, 0);
    final failed = lines.where(
      (line) => line.contains('byoc_token') && line.contains('state=failed'),
    );
    expect(failed, hasLength(1));
    expect(
      failed.single,
      allOf(
        contains('reason=${AppErrorCode.byocLocationUnavailable}'),
        contains('errorCode=${AppErrorCode.byocLocationUnavailable}'),
        contains('problem=unavailable'),
        contains('origin=local'),
      ),
    );
    expect(
      lines.any((line) => line.contains(AppErrorCode.byocUnknown)),
      isFalse,
    );
    expect(lines.any((line) => line.contains('private-token')), isFalse);
  });

  for (final provider in CloudChoice.values) {
    test(
      '${provider.name} shared x86 comes before cheaper dedicated',
      () async {
        final fixture = SetupFixture();
        final cloud = provider == CloudChoice.hetzner
            ? fixture.cloud
            : fixture.ocean;
        cloud.catalog = [
          const CloudServerType(
            id: 'dedicated',
            cores: 4,
            memoryGb: 8,
            architecture: 'x86',
            locations: ['fsn1'],
            sharedCpu: false,
            prices: [CloudPrice(hourly: '0.01', monthly: '1', currency: 'EUR')],
          ),
          const CloudServerType(
            id: 'shared',
            cores: 2,
            memoryGb: 4,
            architecture: 'x86',
            locations: ['fsn1'],
            prices: [CloudPrice(hourly: '0.02', monthly: '2', currency: 'EUR')],
          ),
        ];
        final controller = fixture.controller();
        addTearDown(controller.dispose);
        await controller.initialize();
        controller.choose(provider);
        await controller.validateToken('fixture-token', remember: false);
        expect(controller.selected!.size, 'shared');
        expect(controller.offers.map((o) => o.size), ['shared', 'dedicated']);
      },
    );
  }
}

void oceanOfferTests() {
  test(
    'DO offers available sizes and regions with IPv4 already included',
    () async {
      // Representative sizes/regions responses, not a live availability claim.
      // https://docs.digitalocean.com/reference/api/digitalocean/
      final cloud = DigitalOceanClient(
        adapter: FixtureAdapter(
          (request) => reply(
            request.uri.path.endsWith('regions')
                ? {
                    'regions': [
                      {'slug': 'nyc3', 'name': 'New York 3', 'available': true},
                      {
                        'slug': 'nyc1',
                        'name': 'New York 1',
                        'available': false,
                      },
                    ],
                  }
                : {
                    'sizes': [
                      for (final row in [
                        ('c-2', 4096, true, 'nyc3', 42),
                        ('s-2vcpu-4gb', 4096, true, 'nyc1', 24),
                        ('s-1vcpu-2gb', 2048, true, 'nyc3', 12),
                        ('s-1vcpu-1gb', 1024, true, 'nyc3', 6),
                        ('s-retired', 2048, false, 'nyc3', 5),
                      ])
                        {
                          'slug': row.$1,
                          'memory': row.$2,
                          'available': row.$3,
                          'regions': [row.$4],
                          'price_monthly': row.$5,
                          'vcpus': 2,
                          'price_hourly': 0.01,
                        },
                    ],
                  },
          ),
        ),
      );
      addTearDown(cloud.close);
      final fixture = SetupFixture();
      final controller = fixture.controller();
      addTearDown(controller.dispose);
      controller.clients[CloudChoice.digitalOcean] = _OceanCatalogCloud(cloud);
      await controller.initialize();
      controller.choose(CloudChoice.digitalOcean);
      await controller.validateToken('fixture-token', remember: false);
      expect(controller.selected!.size, 's-1vcpu-2gb');
      expect(controller.selected!.monthly, 12);
      expect(controller.selected!.currency, 'USD');
      expect(controller.offers.map((o) => o.size), ['s-1vcpu-2gb', 'c-2']);
      expect(controller.offers.every((o) => o.region == 'nyc3'), isTrue);
    },
  );
}

class _OceanCatalogCloud extends FakeCloud {
  _OceanCatalogCloud(this.cloud) : super(ByocProvider.digitalOcean);
  final DigitalOceanClient cloud;
  @override
  listLocations(String token) => cloud.listLocations(token);
  @override
  listServerTypes(String token) => cloud.listServerTypes(token);
}

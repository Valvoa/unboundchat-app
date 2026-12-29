// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';

import 'byoc_models.dart';
import 'cloud_http.dart';
import 'cloud_init_renderer.dart';

/// Direct DigitalOcean API client. A pre-created tag firewall protects droplets
/// from their first boot, avoiding a create-then-attach exposure window.
/// API: https://docs.digitalocean.com/reference/api/digitalocean/
final class DigitalOceanClient implements RetirableCloudProviderClient {
  DigitalOceanClient({
    HttpClientAdapter? adapter,
    Duration deadline = const Duration(seconds: 30),
    this.pollAttempts = 120,
    this.pollInterval = const Duration(seconds: 5),
    Future<void> Function(Duration)? sleep,
  }) : _http = CloudHttp(
         'https://api.digitalocean.com/v2',
         adapter: adapter,
         deadline: deadline,
       ),
       _sleep = sleep;

  final CloudHttp _http;
  final int pollAttempts;
  final Duration pollInterval;
  final Future<void> Function(Duration)? _sleep;

  @override
  ByocProvider get provider => ByocProvider.digitalOcean;
  @override
  int get userDataLimit => 64 * 1024;

  @override
  Future<List<CloudLocation>> listLocations(String token) async =>
      (await _http.pages(token, '/regions', 'regions'))
          .map(
            (row) => CloudLocation(
              identifier(row['slug']),
              row['name'] as String,
              available: row['available'] == true,
            ),
          )
          .toList();

  @override
  Future<List<CloudServerType>> listServerTypes(
    String token,
  ) async => (await _http.pages(token, '/sizes', 'sizes'))
      .map(
        (row) => CloudServerType(
          id: identifier(row['slug']),
          cores: row['vcpus'] as int,
          memoryGb: (row['memory'] as num) / 1024,
          architecture: 'x86',
          available: row['available'] == true,
          sharedCpu: (row['slug'] as String).startsWith('s-'),
          locations: (row['regions'] as List).cast<String>(),
          prices: [
            CloudPrice(
              hourly: '${row['price_hourly']}',
              // Droplet IPv4 is included in the size quote.
              // https://docs.digitalocean.com/products/droplets/details/pricing/
              monthly: '${row['price_monthly']}',
              currency: 'USD',
            ),
          ],
        ),
      )
      .toList();

  @override
  Future<List<CloudImage>> listImages(String token) async =>
      (await _http.pages(
            token,
            '/images',
            'images',
            query: {'type': 'distribution', 'private': false},
          ))
          .where(
            (row) =>
                row['slug'] == 'ubuntu-24-04-x64' &&
                row['status'] == 'available',
          )
          .map(
            (row) => CloudImage(
              identifier(row['slug']),
              row['name'] as String,
              'x86',
            ),
          )
          .toList();

  @override
  Future<String?> findFirewall(String token, String operationId) async {
    final name = resourceName(operationId);
    final rows = (await _http.pages(
      token,
      '/firewalls',
      'firewalls',
    )).where((row) => row['name'] == name).toList();
    if (rows.length > 1) {
      throw const ByocException.conflict(ByocConflict.firewallAmbiguous);
    }
    if (rows.isEmpty) return null;
    final row = rows.single;
    if (objects(row['inbound_rules']).isNotEmpty ||
        !(row['tags'] as List).contains(name) ||
        row['status'] != 'succeeded' ||
        (row['pending_changes'] as List).isNotEmpty) {
      throw const ByocException(ByocFailure.unknown);
    }
    return identifier(row['id']);
  }

  @override
  Future<String> createFirewall(String token, String operationId) async {
    final name = resourceName(operationId);
    // Tag creation is idempotent in DO. Tag is free, contains no user data.
    await _http.request(token, 'POST', '/tags', data: {'name': name});
    final body = await _http.request(
      token,
      'POST',
      '/firewalls',
      data: {
        'name': name,
        'tags': [name],
        'inbound_rules': <Object>[],
        'outbound_rules': [
          for (final protocol in ['tcp', 'udp', 'icmp'])
            {
              'protocol': protocol,
              if (protocol != 'icmp') 'ports': 'all',
              'destinations': {
                'addresses': ['0.0.0.0/0', '::/0'],
              },
            },
        ],
      },
    );
    final row = object(body['firewall']);
    final id = identifier(row['id']);
    try {
      for (var attempt = 0; attempt < pollAttempts; attempt++) {
        final current = object(
          (await _http.request(token, 'GET', '/firewalls/$id'))['firewall'],
        );
        if (current['status'] == 'failed') {
          throw const ByocException(ByocFailure.unknown);
        }
        if (current['status'] == 'succeeded' &&
            (current['pending_changes'] as List).isEmpty) {
          return id;
        }
        if (attempt + 1 < pollAttempts) {
          await _http.pause(pollInterval, sleep: _sleep);
        }
      }
      throw const ByocException(ByocFailure.unknown, timedOut: true);
    } on ByocException catch (error) {
      // A later read rejection cannot undo the successful create. Keep the
      // write-ahead intent so recovery finds this firewall rather than another.
      throw ByocException(ByocFailure.unknown, timedOut: error.timedOut);
    }
  }

  @override
  Future<CloudServer?> findServer(String token, String operationId) async {
    final name = resourceName(operationId);
    final rows = await _http.pages(
      token,
      '/droplets',
      'droplets',
      query: {'tag_name': name},
    );
    if (rows.length > 1) {
      throw const ByocException.conflict(ByocConflict.serverAmbiguous);
    }
    if (rows.isEmpty) return null;
    if (rows.single['name'] != name) {
      throw const ByocException.conflict(ByocConflict.serverIdentityMismatch);
    }
    return _server(rows.single);
  }

  @override
  Future<CloudServer> createServer(
    String token,
    CloudCreateRequest request,
  ) async {
    checkUserDataSize(request.userData, maxBytes: userDataLimit);
    final firewall = object(
      (await _http.request(
        token,
        'GET',
        '/firewalls/${identifier(request.firewallId)}',
      ))['firewall'],
    );
    final name = resourceName(request.operationId);
    if (firewall['name'] != name ||
        objects(firewall['inbound_rules']).isNotEmpty ||
        !(firewall['tags'] as List).contains(name) ||
        firewall['status'] != 'succeeded' ||
        (firewall['pending_changes'] as List).isNotEmpty) {
      throw const ByocException(ByocFailure.unknown);
    }
    final body = await _http.request(
      token,
      'POST',
      '/droplets',
      data: {
        'name': name,
        'region': request.location,
        'size': request.serverType,
        'image': int.tryParse(request.image) ?? request.image,
        'user_data': request.userData,
        'ssh_keys': <Object>[],
        'tags': [name],
        'backups': false,
        'ipv6': false,
        'monitoring': false,
      },
    );
    final actions = objects(object(body['links'])['actions']);
    if (actions.length != 1) throw const ByocException(ByocFailure.unknown);
    return _server(
      object(body['droplet']),
      actionId: identifier(actions.single['id']),
    );
  }

  @override
  Future<CloudServer?> readServer(String token, String serverId) async {
    final body = await _http.request(
      token,
      'GET',
      '/droplets/${numericId(serverId)}',
      missingIsEmpty: true,
      operation: 'byoc_server_read',
    );
    return body.isEmpty ? null : _server(object(body['droplet']));
  }

  @override
  Future<CloudServer> waitUntilRunning(String token, CloudServer server) async {
    for (var attempt = 0; attempt < pollAttempts; attempt++) {
      var actionDone = true;
      if (server.actionId != null) {
        final body = await _http.request(
          token,
          'GET',
          '/actions/${numericId(server.actionId!)}',
        );
        final status = object(body['action'])['status'];
        if (status == 'errored') throw const ByocException(ByocFailure.unknown);
        actionDone = status == 'completed';
      }
      final current = await readServer(token, server.id);
      if (current == null) throw const ByocException(ByocFailure.unknown);
      if (actionDone && current.status == CloudServerStatus.running) {
        return current;
      }
      if (attempt + 1 < pollAttempts) {
        await _http.pause(pollInterval, sleep: _sleep);
      }
    }
    throw const ByocException(ByocFailure.unknown, timedOut: true);
  }

  @override
  Future<void> deleteServer(String token, String serverId) async {
    await _http.request(
      token,
      'DELETE',
      '/droplets/${numericId(serverId)}',
      missingIsEmpty: true,
      operation: 'byoc_server_delete',
    );
    for (var attempt = 0; attempt < pollAttempts; attempt++) {
      if (await readServer(token, serverId) == null) return;
      if (attempt + 1 < pollAttempts) {
        await _http.pause(pollInterval, sleep: _sleep);
      }
    }
    throw const ByocException(ByocFailure.unknown, timedOut: true);
  }

  @override
  Future<void> deleteFirewall(String token, String firewallId) async {
    final path = '/firewalls/${identifier(firewallId)}';
    await _http.request(
      token,
      'DELETE',
      path,
      missingIsEmpty: true,
      operation: 'byoc_firewall_delete',
    );
    for (var attempt = 0; attempt < pollAttempts; attempt++) {
      final remaining = await _http.request(
        token,
        'GET',
        path,
        missingIsEmpty: true,
        operation: 'byoc_firewall_delete_confirm',
      );
      if (remaining.isEmpty) return;
      if (attempt + 1 < pollAttempts) {
        await _http.pause(pollInterval, sleep: _sleep);
      }
    }
    throw const ByocException(ByocFailure.unknown, timedOut: true);
  }

  @override
  Future<void> deleteOperationMetadata(String token, String operationId) async {
    await _http.request(
      token,
      'DELETE',
      '/tags/${resourceName(operationId)}',
      missingIsEmpty: true,
      operation: 'byoc_metadata_delete',
    );
  }

  CloudServer _server(Map<String, dynamic> row, {String? actionId}) =>
      CloudServer(identifier(row['id']), switch (row['status']) {
        'active' => CloudServerStatus.running,
        'new' => CloudServerStatus.starting,
        'off' => CloudServerStatus.stopped,
        _ => CloudServerStatus.unknown,
      }, actionId: actionId);

  @override
  void retire() => _http.retire();

  void close() => _http.close();
}

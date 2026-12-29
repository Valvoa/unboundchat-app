// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';

import 'byoc_models.dart';
import 'cloud_http.dart';
import 'cloud_init_renderer.dart';

/// Direct Hetzner Cloud API client. Never sends tokens to an app server.
/// API: https://docs.hetzner.cloud/reference/cloud
final class HetznerCloudClient implements RetirableCloudProviderClient {
  HetznerCloudClient({
    HttpClientAdapter? adapter,
    Duration deadline = const Duration(seconds: 30),
    this.pollAttempts = 120,
    this.pollInterval = const Duration(seconds: 5),
    Future<void> Function(Duration)? sleep,
  }) : _http = CloudHttp(
         'https://api.hetzner.cloud/v1',
         adapter: adapter,
         deadline: deadline,
       ),
       _sleep = sleep;

  final CloudHttp _http;
  final int pollAttempts;
  final Duration pollInterval;
  final Future<void> Function(Duration)? _sleep;

  @override
  ByocProvider get provider => ByocProvider.hetzner;
  @override
  int get userDataLimit => 32 * 1024;

  @override
  Future<List<CloudLocation>> listLocations(String token) async =>
      (await _http.pages(token, '/locations', 'locations'))
          .map(
            (row) => CloudLocation(
              identifier(row['name']),
              row['description'] as String,
            ),
          )
          .toList();

  @override
  Future<List<CloudServerType>> listServerTypes(String token) async {
    final pricing = object(
      (await _http.request(token, 'GET', '/pricing'))['pricing'],
    );
    final currency = pricing['currency'] as String;
    final ipv4 = objects(pricing['primary_ips'])
        .where((row) => row['type'] == 'ipv4')
        .expand((row) => objects(row['prices']))
        .toList();
    return (await _http.pages(token, '/server_types', 'server_types')).map((
      row,
    ) {
      final locations = objects(row['locations'])
          .where(
            (location) =>
                location['available'] == true &&
                location['deprecation'] == null,
          )
          .map((location) => identifier(location['name']))
          .toSet();
      // A listed price is not proof of capacity or of continued support.
      final prices = objects(row['prices'])
          .where(
            (price) =>
                locations.contains(price['location']) &&
                ipv4.any((ip) => ip['location'] == price['location']),
          )
          .toList();
      return CloudServerType(
        id: identifier(row['name']),
        cores: row['cores'] as int,
        memoryGb: (row['memory'] as num).toDouble(),
        architecture: row['architecture'] as String,
        // Absence of `deprecated` does not indicate
        // retirement. `deprecation` is the current signal, and the location
        // filter above already applies the per-location one.
        available:
            row['deprecated'] != true &&
            row['deprecation'] == null &&
            prices.isNotEmpty,
        sharedCpu: row['cpu_type'] == 'shared',
        locations: prices
            .map((price) => identifier(price['location']))
            .toList(),
        prices: prices
            .map(
              (price) => CloudPrice(
                hourly: object(price['price_hourly'])['gross'] as String,
                monthly: object(price['price_monthly'])['gross'] as String,
                monthlyIpv4:
                    object(
                          ipv4.firstWhere(
                            (ip) => ip['location'] == price['location'],
                          )['price_monthly'],
                        )['gross']
                        as String,
                currency: currency,
                location: identifier(price['location']),
              ),
            )
            .toList(),
      );
    }).toList();
  }

  @override
  Future<List<CloudImage>> listImages(String token) async =>
      (await _http.pages(
            token,
            '/images',
            'images',
            query: {'type': 'system', 'architecture': 'x86'},
          ))
          .where(
            (row) =>
                row['status'] == 'available' && row['name'] == 'ubuntu-24.04',
          )
          .map(
            (row) => CloudImage(
              identifier(row['id']),
              row['name'] as String,
              row['architecture'] as String,
            ),
          )
          .toList();

  @override
  Future<String?> findFirewall(String token, String operationId) async {
    resourceName(operationId);
    final rows = await _http.pages(
      token,
      '/firewalls',
      'firewalls',
      query: {'label_selector': 'unbound-operation=$operationId'},
    );
    if (rows.length > 1) {
      throw const ByocException.conflict(ByocConflict.firewallAmbiguous);
    }
    if (rows.isEmpty) return null;
    final row = rows.single;
    if (row['name'] != resourceName(operationId) ||
        objects(row['rules']).isNotEmpty) {
      throw const ByocException.conflict(ByocConflict.firewallIdentityMismatch);
    }
    return identifier(row['id']);
  }

  @override
  Future<String> createFirewall(String token, String operationId) async {
    final body = await _http.request(
      token,
      'POST',
      '/firewalls',
      data: {
        'name': resourceName(operationId),
        'labels': {'unbound-operation': operationId},
        // Empty incoming rules means DROP. Empty outgoing rules means ACCEPT.
        'rules': <Object>[],
      },
    );
    return identifier(object(body['firewall'])['id']);
  }

  @override
  Future<CloudServer?> findServer(String token, String operationId) async {
    resourceName(operationId);
    final rows = await _http.pages(
      token,
      '/servers',
      'servers',
      query: {'label_selector': 'unbound-operation=$operationId'},
    );
    if (rows.length > 1) {
      throw const ByocException.conflict(ByocConflict.serverAmbiguous);
    }
    if (rows.isEmpty) return null;
    if (rows.single['name'] != resourceName(operationId)) {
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
    final body = await _http.request(
      token,
      'POST',
      '/servers',
      data: {
        'name': resourceName(request.operationId),
        'server_type': request.serverType,
        'image': int.tryParse(request.image) ?? request.image,
        'location': request.location,
        'user_data': request.userData,
        'ssh_keys': <Object>[],
        'labels': {'unbound-operation': request.operationId},
        'firewalls': [
          {'firewall': numericId(request.firewallId)},
        ],
        'start_after_create': true,
        'automount': false,
        'public_net': {'enable_ipv4': true, 'enable_ipv6': false},
      },
    );
    final actionId = identifier(object(body['action'])['id']);
    return _server(object(body['server']), actionId: actionId);
  }

  @override
  Future<CloudServer?> readServer(String token, String serverId) async {
    final body = await _http.request(
      token,
      'GET',
      '/servers/${numericId(serverId)}',
      missingIsEmpty: true,
      operation: 'byoc_server_read',
    );
    return body.isEmpty ? null : _server(object(body['server']));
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
        if (status == 'error') throw const ByocException(ByocFailure.unknown);
        actionDone = status == 'success';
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
    final body = await _http.request(
      token,
      'DELETE',
      '/servers/${numericId(serverId)}',
      missingIsEmpty: true,
      operation: 'byoc_server_delete',
    );
    final action = body['action'];
    final actionId = action == null ? null : identifier(object(action)['id']);
    // DELETE is asynchronous: do not claim billing has stopped until absent.
    for (var attempt = 0; attempt < pollAttempts; attempt++) {
      var actionDone = true;
      if (actionId != null) {
        final result = await _http.request(
          token,
          'GET',
          '/actions/${numericId(actionId)}',
          operation: 'byoc_server_delete_wait',
        );
        final action = object(result['action']);
        if (action['status'] == 'error') {
          throw mapCloudError(200, {'error': action['error']});
        }
        actionDone = action['status'] == 'success';
      }
      if (actionDone && await readServer(token, serverId) == null) return;
      if (attempt + 1 < pollAttempts) {
        await _http.pause(pollInterval, sleep: _sleep);
      }
    }
    throw const ByocException(ByocFailure.unknown, timedOut: true);
  }

  @override
  Future<void> deleteFirewall(String token, String firewallId) async {
    final path = '/firewalls/${numericId(firewallId)}';
    final attempts = pollAttempts.clamp(1, 5);
    for (var attempt = 0; attempt < attempts; attempt++) {
      try {
        await _http.request(
          token,
          'DELETE',
          path,
          missingIsEmpty: true,
          operation: 'byoc_firewall_delete',
        );
        final remaining = await _http.request(
          token,
          'GET',
          path,
          missingIsEmpty: true,
          operation: 'byoc_firewall_delete_confirm',
        );
        if (remaining.isEmpty) return;
      } on ByocException catch (error) {
        if (error.httpStatus != 422 ||
            error.providerCode != 'resource_in_use') {
          rethrow;
        }
        // The delete action can finish before firewall detachment settles.
        if (attempt + 1 == attempts) rethrow;
      }
      if (attempt + 1 < attempts) {
        await _http.pause(
          pollInterval * (1 << attempt.clamp(0, 3)),
          sleep: _sleep,
        );
      }
    }
    throw const ByocException(ByocFailure.unknown, timedOut: true);
  }

  @override
  Future<void> deleteOperationMetadata(String token, String operationId) async {
    resourceName(operationId);
  }

  CloudServer _server(Map<String, dynamic> row, {String? actionId}) =>
      CloudServer(identifier(row['id']), switch (row['status']) {
        'running' => CloudServerStatus.running,
        'initializing' || 'starting' => CloudServerStatus.starting,
        'off' || 'stopping' => CloudServerStatus.stopped,
        _ => CloudServerStatus.unknown,
      }, actionId: actionId);

  @override
  void retire() => _http.retire();

  void close() => _http.close();
}

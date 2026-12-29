// SPDX-License-Identifier: MIT
/// Shared device-key gateway membership for every store in one repository.
final class HermesE2eGatewayRegistry {
  Set<String> _ids = {};

  Set<String> get ids => _ids;

  /// Copies discovery input and returns gateways whose verification retired.
  Set<String> replace(Set<String> ids) {
    final retired = _ids.difference(ids);
    _ids = Set.of(ids);
    return retired;
  }
}

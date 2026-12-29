import 'dart:async';
import 'dart:io';

import '../../../core/errors/exceptions.dart';

/// Signature for host lookups so tests can inject fake resolvers.
typedef BrowserHostLookup = Future<List<InternetAddress>> Function(String host);

/// Returns true when an address must never be reached by an agent network
/// capability.
///
/// The allow side is intentionally narrow: IPv4 must not belong to an IANA
/// special-purpose range, and IPv6 must be globally routable unicast outside
/// the special-purpose prefixes below. IPv4-mapped IPv6 addresses are checked
/// as IPv4 so alternate loopback/private spellings cannot bypass the policy.
bool isBlockedBrowserAddress(InternetAddress address) {
  if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
    return true;
  }
  final raw = address.rawAddress;
  if (address.type == InternetAddressType.IPv4 && raw.length == 4) {
    return _isBlockedIpv4(raw);
  }
  if (address.type == InternetAddressType.IPv6 && raw.length == 16) {
    final isIpv4Wrapper = raw.take(10).every((byte) => byte == 0);
    if (isIpv4Wrapper && raw[10] == 0xff && raw[11] == 0xff) {
      return _isBlockedIpv4(raw.sublist(12));
    }
    if (isIpv4Wrapper && raw[10] == 0 && raw[11] == 0) {
      return true;
    }

    // Only global-unicast 2000::/3 is eligible.
    if ((raw[0] & 0xe0) != 0x20) return true;
    // IETF protocol assignments (2001::/23), documentation (2001:db8::/32
    // and 3fff::/20), and 6to4 (2002::/16) are not public fetch targets.
    if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] <= 0x01) return true;
    if (raw[0] == 0x20 && raw[1] == 0x01 && raw[2] == 0x0d && raw[3] == 0xb8) {
      return true;
    }
    if (raw[0] == 0x20 && raw[1] == 0x02) return true;
    if (raw[0] == 0x3f && (raw[1] & 0xf0) == 0xf0) return true;
    return false;
  }
  return true;
}

bool _isBlockedIpv4(List<int> octets) {
  if (octets.length != 4) return true;
  final first = octets[0];
  final second = octets[1];
  final third = octets[2];
  return first == 0 ||
      first == 10 ||
      first == 127 ||
      (first == 100 && second >= 64 && second <= 127) ||
      (first == 169 && second == 254) ||
      (first == 172 && second >= 16 && second <= 31) ||
      (first == 192 &&
          (second == 0 ||
              second == 168 ||
              (second == 31 && third == 196) ||
              (second == 52 && third == 193) ||
              (second == 88 && third == 99) ||
              (second == 175 && third == 48))) ||
      (first == 198 &&
          ((second == 18 || second == 19) || (second == 51 && third == 100))) ||
      (first == 203 && second == 0 && third == 113) ||
      first >= 224;
}

/// Resolves [host] once and returns the exact public addresses that a caller
/// may pin its socket to. Resolution failure, an empty answer, or any blocked
/// answer fails closed.
Future<List<InternetAddress>> resolvePublicBrowserHost(
  String host, {
  BrowserHostLookup? lookup,
  Duration timeout = const Duration(seconds: 4),
}) async {
  final literal = InternetAddress.tryParse(host);
  late final List<InternetAddress> addresses;
  try {
    addresses = literal == null
        ? await (lookup ?? InternetAddress.lookup)(host).timeout(timeout)
        : <InternetAddress>[literal];
  } catch (_) {
    throw const BrowserHostResolutionException('blocked_or_unresolved_host');
  }
  if (addresses.isEmpty || addresses.any(isBlockedBrowserAddress)) {
    throw const BrowserHostResolutionException('blocked_or_unresolved_host');
  }
  return List<InternetAddress>.unmodifiable(addresses);
}

/// Indicates that a browser host could not be resolved exclusively to public
/// addresses. Lookup failures, empty answers, and any blocked address fail here.
class BrowserHostResolutionException with LoggableError implements Exception {
  const BrowserHostResolutionException(this.code);

  final String code;

  @override
  String get errorCode => switch (code) {
    'blocked_or_unresolved_host' =>
      AppErrorCode.agentBrowserHostBlockedOrUnresolved,
    _ => AppErrorCode.agentBrowserHostResolutionUnclassified,
  };
}

/// Resolves [host] and returns true when any resolved address is blocked.
///
/// IP literals are checked without a lookup. Lookup failures return false so
/// unreachable hosts fail naturally in the engine instead of being reported
/// as policy blocks; the sync literal checks in BrowserUrlPolicy still apply
/// first. Note this is best-effort: a DNS answer can change between this
/// check and the engine's own resolution (DNS rebinding), so it reduces,
/// not eliminates, private-network exposure.
Future<bool> browserHostResolvesToBlockedAddress(
  String host, {
  BrowserHostLookup? lookup,
  Duration timeout = const Duration(seconds: 4),
}) async {
  final literal = InternetAddress.tryParse(host);
  if (literal != null) return isBlockedBrowserAddress(literal);
  final resolver = lookup ?? InternetAddress.lookup;
  List<InternetAddress> addresses;
  try {
    addresses = await resolver(host).timeout(timeout);
  } on Exception {
    return false;
  }
  if (addresses.isEmpty) return false;
  return addresses.any(isBlockedBrowserAddress);
}

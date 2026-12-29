import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// WebKit checks these URL shapes before a resource request reaches the network.
///
/// Each rule uses only anchors, groups, classes, and repetitions supported by
/// WebKit content rules. There is no alternation. Opaque numeric IPv4 spellings
/// are denied as a class because WebKit may interpret them as private addresses.
class AppleBrowserBoundary {
  AppleBrowserBoundary._();

  static const _authority = r'^https?://([^/?#@]*@)?';
  static const _end = r'(:[0-9]+)?([/?#].*)?$';

  /// URL patterns accepted by WebKit's content rule engine.
  static final List<String> urlFilters = List.unmodifiable([
    // Local names, including a final DNS root dot.
    '${_authority}localhost\\.?$_end',
    for (final suffix in ['localhost', 'local', 'internal', 'home\\.arpa'])
      '$_authority[^/?#@]*\\.$suffix\\.?$_end',
    // IPv4 private, loopback, link-local, CGNAT and multicast ranges.
    for (final host in [
      r'0(\.[0-9]+){0,3}',
      r'10(\.[0-9]+){1,3}',
      r'127(\.[0-9]+){1,3}',
      r'169\.254(\.[0-9]+){0,2}',
      r'172\.1[6-9](\.[0-9]+){0,2}',
      r'172\.2[0-9](\.[0-9]+){0,2}',
      r'172\.3[0-1](\.[0-9]+){0,2}',
      r'192\.168(\.[0-9]+){0,2}',
      r'100\.6[4-9](\.[0-9]+){0,2}',
      r'100\.[7-9][0-9](\.[0-9]+){0,2}',
      r'100\.1[0-1][0-9](\.[0-9]+){0,2}',
      r'100\.12[0-7](\.[0-9]+){0,2}',
      r'22[4-9](\.[0-9]+){0,3}',
      r'23[0-9](\.[0-9]+){0,3}',
      r'24[0-9](\.[0-9]+){0,3}',
      r'25[0-5](\.[0-9]+){0,3}',
    ])
      '$_authority$host$_end',
    // One-part decimal, hexadecimal and octal forms are ambiguous to a URL
    // parser. Block them rather than let a private spelling slip through.
    '$_authority[0-9]{4,}$_end',
    '${_authority}0x[0-9a-f]+$_end',
    '${_authority}0[0-9]{1,}$_end',
    '$_authority[0-9a-fx.]*0x[0-9a-fx.]+$_end',
    '${_authority}0[0-9]+(\\.[0-9]+)*$_end',
    '$_authority[0-9]+(\\.[0-9]+)*\\.0[0-9]+(\\.[0-9]+)*$_end',
    // IPv6 private and non-global prefixes start outside 2000::/3. This also
    // catches IPv4-mapped loopback/private forms that start with "::".
    '$_authority\\[[^23][0-9a-f:.]*\\]$_end',
    // WebKit cannot use a negative lookahead here. Spell out the short scheme
    // prefixes; about: and data: are reserved for the initial document only.
    r'^[b-ce-gi-z][a-z0-9+.-]*:',
    r'^a:', r'^a[^b][a-z0-9+.-]*:', r'^ab[^o][a-z0-9+.-]*:',
    r'^abo[^u][a-z0-9+.-]*:', r'^abou[^t][a-z0-9+.-]*:',
    r'^about[^:][a-z0-9+.-]*:',
    r'^about:[^b]', r'^about:b[^l]', r'^about:bl[^a]',
    r'^about:bla[^n]', r'^about:blan[^k]', r'^about:blank[^?#]',
    r'^d:', r'^d[^a][a-z0-9+.-]*:', r'^da[^t][a-z0-9+.-]*:',
    r'^dat[^a][a-z0-9+.-]*:', r'^data[^:][a-z0-9+.-]*:',
    r'^h:', r'^h[^t][a-z0-9+.-]*:', r'^ht[^t][a-z0-9+.-]*:',
    r'^htt[^p][a-z0-9+.-]*:', r'^http[^s:][a-z0-9+.-]*:',
    r'^https[^:][a-z0-9+.-]*:',
  ]);

  /// Native rules installed before the first network navigation.
  static final List<ContentBlocker> contentBlockers = List.unmodifiable([
    for (final filter in urlFilters)
      ContentBlocker(
        trigger: ContentBlockerTrigger(urlFilter: filter),
        action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
      ),
  ]);

  /// Pure Dart mirror of the small regular-expression subset above.
  static bool blocksUrl(String url) => urlFilters.any(
    (filter) => RegExp(filter, caseSensitive: false).hasMatch(url),
  );
}

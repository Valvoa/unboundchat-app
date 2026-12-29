import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/local_data/local_data_identity.dart';

/// Small account-scoped index of hosts visited by the agent browser.
abstract interface class BrowserVisitedSiteStore {
  Future<List<String>> hosts();
  Future<void> remember(String host);
  Future<void> forget(String domain);
  Future<void> forgetAll();
}

/// Keeps at most 200 hosts; cookies stay in the browser profile.
class SharedPreferencesBrowserVisitedSiteStore
    implements BrowserVisitedSiteStore {
  SharedPreferencesBrowserVisitedSiteStore({
    required this.identity,
    required Future<SharedPreferences> Function() preferences,
  }) : _preferences = preferences;

  static const _key = 'agent_browser_visited_hosts_v1';
  final LocalDataIdentity identity;
  final Future<SharedPreferences> Function() _preferences;
  Future<void> _tail = Future<void>.value();

  String get _scopedKey => localDataPreferenceKey(identity, _key);

  @override
  Future<List<String>> hosts() async =>
      (await _preferences()).getStringList(_scopedKey) ?? const [];

  Future<void> _write(Future<void> Function(SharedPreferences) work) async {
    final previous = _tail;
    final completion = Completer<void>();
    // The queue tracks settlement, while the returned future carries the error
    // to the calling browser operation's diagnostic owner.
    _tail = completion.future;
    await previous;
    try {
      await work(await _preferences());
    } finally {
      completion.complete();
    }
  }

  @override
  Future<void> remember(String host) {
    final normalized = host.toLowerCase();
    if (normalized.length > 253 ||
        !RegExp(r'^[a-z0-9.-]+$').hasMatch(normalized)) {
      return Future<void>.value();
    }
    return _write((preferences) async {
      final current = preferences.getStringList(_scopedKey) ?? const [];
      await preferences.setStringList(
        _scopedKey,
        [
          normalized,
          ...current.where((entry) => entry != normalized),
        ].take(200).toList(),
      );
    });
  }

  @override
  Future<void> forget(String domain) => _write((preferences) async {
    final current = preferences.getStringList(_scopedKey) ?? const [];
    await preferences.setStringList(
      _scopedKey,
      current
          .where((host) => host != domain && !host.endsWith('.$domain'))
          .toList(),
    );
  });

  @override
  Future<void> forgetAll() => _write((preferences) async {
    await preferences.remove(_scopedKey);
  });
}

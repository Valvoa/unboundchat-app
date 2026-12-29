// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

/// A persisted spend fence. Unknown requests retain their worst-case charge,
/// even after restart; a crash can never reset the USD 5 cap.
final class IconGenerationBudget {
  IconGenerationBudget(this.file) {
    file.parent.createSync(recursive: true);
    final lockFile = File('${file.path}.lock');
    _identity =
        '${file.parent.resolveSymbolicLinksSync()}/${file.uri.pathSegments.last}.lock';
    if (!_owners.add(_identity)) {
      throw StateError('Cost ledger already owned; generation refused');
    }
    try {
      _lock = lockFile.openSync(mode: FileMode.append);
      // Nonblocking: a second generator must refuse before loading stale costs.
      // Keep this inode across ledger renames and crashes.
      _lock!.lockSync(FileLock.exclusive);
      _load();
    } catch (error) {
      _owners.remove(_identity);
      _lock?.closeSync();
      rethrow;
    }
  }

  void _load() {
    if (file.existsSync()) {
      final saved = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      for (final entry in (saved['requests'] as List).cast<Map>()) {
        final row = entry.cast<String, dynamic>();
        final reserved = row['reserved'];
        final actual = row['actual'];
        if (reserved is! num ||
            !reserved.isFinite ||
            reserved <= 0 ||
            actual != null &&
                (actual is! num || !actual.isFinite || actual < 0)) {
          throw StateError('Corrupt cost ledger; generation refused');
        }
        if (actual is num && actual > reserved + 1e-9) {
          throw StateError(
            'Provider exceeded reserved pricing; reconcile first',
          );
        }
        _requests.add(row);
      }
    }
    if (committed > cap + 1e-9) throw StateError('Budget already exceeded');
  }

  static const cap = 5.0;
  // Provider routing forbids higher prices, per-request fees and images.
  static const promptPerMillion = 0.1;
  static const completionPerMillion = 0.4;
  final File file;
  static final _owners = <String>{};
  RandomAccessFile? _lock;
  late final String _identity;
  bool _closed = false;

  /// Release only after all paid requests have settled or retained reservations.
  void close() {
    if (_closed) return;
    _closed = true;
    _owners.remove(_identity);
    _lock!.closeSync();
  }

  void _requireOwner() {
    if (_closed) throw StateError('Cost ledger owner is closed');
  }

  final _requests = <Map<String, dynamic>>[];
  double get actual => _requests.fold(
    0.0,
    (sum, row) => sum + ((row['actual'] as num?)?.toDouble() ?? 0),
  );
  double get committed => _requests.fold(
    0.0,
    (sum, row) => sum + ((row['actual'] ?? row['reserved']) as num).toDouble(),
  );
  int get requests => _requests.length;
  int get unknown => _requests.where((row) => row['actual'] == null).length;

  int reserve({
    required String prompt,
    required int maxTokens,
    double promptPrice = promptPerMillion,
    double completionPrice = completionPerMillion,
  }) {
    _requireOwner();
    if (!promptPrice.isFinite ||
        promptPrice < 0 ||
        !completionPrice.isFinite ||
        completionPrice <= 0) {
      throw StateError('Invalid reservation pricing');
    }
    // UTF-8 byte count is a conservative upper bound on text token count;
    // 1024 extra tokens cover the fixed two-message chat framing.
    final inputBound = utf8.encode(prompt).length + 1024;
    final cost =
        (inputBound * promptPrice + maxTokens * completionPrice) / 1000000;
    if (committed + cost > cap) throw StateError('USD 5 budget fence reached');
    _requests.add({
      'reserved': cost,
      'actual': null,
      'promptPerMillion': promptPrice,
      'completionPerMillion': completionPrice,
    });
    _save();
    return _requests.length - 1;
  }

  void settle(int request, Map<String, dynamic> usage) {
    _requireOwner();
    final returnedCost = usage['cost'];
    if (returnedCost is! num || !returnedCost.isFinite || returnedCost < 0) {
      // Do not issue another paid request after unaccounted usage.
      throw StateError('Missing usage cost; reservation retained');
    }
    if (_requests[request]['actual'] != null) {
      throw StateError('Already settled');
    }
    _requests[request]['actual'] = returnedCost.toDouble();
    _requests[request]['promptTokens'] = usage['prompt_tokens'];
    _requests[request]['completionTokens'] = usage['completion_tokens'];
    _save();
    if (committed > cap + 1e-9 ||
        returnedCost >
            (_requests[request]['reserved'] as num).toDouble() + 1e-9) {
      throw StateError('Provider exceeded reserved price; generation stopped');
    }
  }

  void _save() {
    final stage = File('${file.path}.partial');
    stage.writeAsStringSync(
      jsonEncode({
        'capUsd': cap,
        'actualUsd': actual,
        'committedUsd': committed,
        'requests': _requests,
      }),
      flush: true,
    );
    stage.renameSync(file.path);
  }
}

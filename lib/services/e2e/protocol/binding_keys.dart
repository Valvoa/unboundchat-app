// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'protocol.dart';

/// Per-binding authority. Never reuse the account-wide identity for two profiles.
/// Uses a separate protected record so crypto under a stream transaction cannot
/// recursively acquire its own state-store lock.
final class BindingKeys {
  BindingKeys(this.store, {this.readOnly = false}) {
    if (store.record != ProtocolRecord.authority) {
      throw ArgumentError('Separate authority record required');
    }
  }
  final SecureProtocolStore store;
  final bool readOnly;

  Future<T> _read<T>(Future<T> Function(Map<String, dynamic>) read) async =>
      readOnly ? read(await store.readSnapshot()) : store.transaction(read);
  void _requireWriter() {
    if (readOnly) protocolFail('forbidden');
  }

  Future<Map<String, dynamic>> create({
    bool owner = false,
    bool admin = false,
  }) => store.transaction((state) async {
    _requireWriter();
    if (state['signing'] == null) {
      state['signing'] = base64Encode(randomBytes(32));
      state['encryption'] = base64Encode(randomBytes(32));
      state['endpoint'] = hex(randomBytes(16));
      state['keyId'] = hex(randomBytes(16));
      state['admin'] = admin;
      if (owner) state['ownerSeed'] = base64Encode(randomBytes(32));
    }
    return _descriptor(state);
  });

  Future<Map<String, dynamic>> publicDevice() => _read(_descriptor);

  Future<Map<String, dynamic>> _descriptor(Map<String, dynamic> state) async {
    final signing = await Ed25519().newKeyPairFromSeed(_seed(state, 'signing'));
    final encryption = await X25519().newKeyPairFromSeed(
      _seed(state, 'encryption'),
    );
    try {
      return {
        'id': state['endpoint'],
        'key_id': state['keyId'],
        'sign_key': hex((await signing.extractPublicKey()).bytes),
        'enc_key': hex((await encryption.extractPublicKey()).bytes),
        'admin': state['admin'],
      };
    } finally {
      signing.destroy();
      encryption.destroy();
    }
  }

  Future<String?> ownerPublicKey() => _read((state) async {
    if (state['ownerSeed'] == null) return null;
    final pair = await Ed25519().newKeyPairFromSeed(_seed(state, 'ownerSeed'));
    try {
      return hex((await pair.extractPublicKey()).bytes);
    } finally {
      pair.destroy();
    }
  });

  Future<Signature> sign(List<int> bytes, {bool owner = false}) =>
      _read((state) async {
        if (readOnly && owner) protocolFail('forbidden');
        final pair = await Ed25519().newKeyPairFromSeed(
          _seed(state, owner ? 'ownerSeed' : 'signing'),
        );
        try {
          return await Ed25519().sign(bytes, keyPair: pair);
        } finally {
          pair.destroy();
        }
      });

  /// A pinned public descriptor can avoid a second OS read before agreement.
  /// Agreement still reads fresh authority and verifies the descriptor, so an
  /// OS deletion, lock or key replacement is visible on every crypto operation.
  Future<HpkeRecipient> recipient({
    Map<String, dynamic>? expectedDevice,
  }) async {
    final device = expectedDevice == null
        ? await publicDevice()
        : Map<String, dynamic>.of(expectedDevice);
    return HpkeRecipient(
      publicKey: unhex(device['enc_key']),
      agree: (remote) => _read((state) async {
        if (state['endpoint'] != device['id'] ||
            state['keyId'] != device['key_id']) {
          protocolFail('invalid_key');
        }
        final pair = await X25519().newKeyPairFromSeed(
          _seed(state, 'encryption'),
        );
        try {
          // Agreement needs only the encryption descriptor. Deriving a signing
          // descriptor and a second encryption pair per envelope adds no check.
          if (hex((await pair.extractPublicKey()).bytes) != device['enc_key']) {
            protocolFail('invalid_key');
          }
          return await (await X25519().sharedSecretKey(
            keyPair: pair,
            remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
          )).extractBytes();
        } finally {
          pair.destroy();
        }
      }),
    );
  }

  /// Persists new private material before publishing its signed key proposal.
  Future<Map<String, dynamic>> proposeRotation(
    String planId,
    int nextEpoch,
    String previous, {
    bool retainAddCodeEvidence = false,
    void Function()? requireLive,
  }) => store.transaction((state) async {
    _requireWriter();
    requireLive?.call();
    requireHex(planId, 16);
    requireHex(previous, 32);
    requireInteger(nextEpoch, 2);
    final staged = state['staged'];
    if (staged != null) {
      final body = staged['proposal']['body'];
      if (body['plan_id'] != planId ||
          body['next_epoch'] != nextEpoch ||
          body['previous'] != previous) {
        protocolFail('revision_conflict');
      }
      if (retainAddCodeEvidence) await _retainEvidence(state, planId);
      requireLive?.call();
      return protocolMap(staged['proposal']);
    }
    final seed = randomBytes(32), keyId = hex(randomBytes(16));
    final pair = await X25519().newKeyPairFromSeed(seed);
    final signing = await Ed25519().newKeyPairFromSeed(_seed(state, 'signing'));
    try {
      final body = {
        'plan_id': planId,
        'binding': store.binding,
        'next_epoch': nextEpoch,
        'previous': previous,
        'endpoint_id': state['endpoint'],
        'key_id': keyId,
        'enc_key': hex((await pair.extractPublicKey()).bytes),
      };
      final proposal = {
        'body': body,
        'signature': hex(
          (await Ed25519().sign([
            ...domain('key-proposal'),
            ...canonical(body),
          ], keyPair: signing)).bytes,
        ),
      };
      requireLive?.call();
      state['staged'] = {
        'seed': base64Encode(seed),
        'keyId': keyId,
        'proposal': proposal,
      };
      if (retainAddCodeEvidence) await _retainEvidence(state, planId);
      requireLive?.call();
      return proposal;
    } finally {
      pair.destroy();
      signing.destroy();
    }
  });

  Future<void> _retainEvidence(Map<String, dynamic> state, String id) async {
    final records = protocolMap(
      state['addCodeEvidenceKeys'] ?? <String, dynamic>{},
    );
    if (records[id]?['proposal'] != null) return;
    if (records.length >= 4096) protocolFail('limit_exceeded');
    records[id] = {
      ...protocolMap(records[id] ?? <String, dynamic>{}),
      'predecessor':
          records[id]?['predecessor'] ??
          {
            'seed': state['encryption'],
            'public': (await _descriptor(state))['enc_key'],
          },
      'proposal': {
        'seed': state['staged']['seed'],
        'keyId': state['staged']['keyId'],
        'public': state['staged']['proposal']['body']['enc_key'],
      },
    };
    state['addCodeEvidenceKeys'] = records;
  }

  /// R7 A may need a lifetime group read before any plan exists. This saved
  /// recipient never grants ordinary content or stages a replacement key.
  Future<void> retainAddAutoReadKey(String id) =>
      store.transaction((state) async {
        _requireWriter();
        requireHex(id, 16);
        final records = protocolMap(
          state['addCodeEvidenceKeys'] ?? <String, dynamic>{},
        );
        if (records[id] != null) return;
        if (records.length >= 4096) protocolFail('limit_exceeded');
        records[id] = {
          'predecessor': {
            'seed': state['encryption'],
            'public': (await _descriptor(state))['enc_key'],
          },
        };
        state['addCodeEvidenceKeys'] = records;
      });

  /// Only historical evidence uses these retained recipients. Ordinary content
  /// always uses the current key, even while a later rotation is in flight.
  Future<HpkeRecipient> addCodeEvidenceRecipient(String id, String slot) =>
      _read((state) async {
        if (!{'predecessor', 'proposal'}.contains(slot)) {
          protocolFail('invalid_key');
        }
        final saved = state['addCodeEvidenceKeys']?[id]?[slot];
        if (saved == null) protocolFail('invalid_key');
        final public = saved['public'] as String;
        return HpkeRecipient(
          publicKey: unhex(public),
          agree: (remote) => _read((current) async {
            final key = current['addCodeEvidenceKeys']?[id]?[slot];
            if (key == null || key['public'] != public) {
              protocolFail('invalid_key');
            }
            final pair = await X25519().newKeyPairFromSeed(
              base64Decode(key['seed']),
            );
            try {
              return (await X25519().sharedSecretKey(
                keyPair: pair,
                remotePublicKey: SimplePublicKey(
                  remote,
                  type: KeyPairType.x25519,
                ),
              )).extractBytes();
            } finally {
              pair.destroy();
            }
          }),
        );
      });

  Future<void> retireAddCodeEvidence(String id) => store.transaction((s) async {
    _requireWriter();
    s['addCodeEvidenceKeys']?.remove(id);
  });

  /// Keep pin inspection and activation in state -> authority lock order.
  /// A later rotation must not activate between this read and its key update.
  Future<Map<String, dynamic>> activatePinned(SecureProtocolStore stateStore) =>
      stateStore.transaction((state) async {
        await activate(protocolMap(state['list']), state['owner'] as String);
        return state;
      });

  /// Caller supplies the already pinned owner and committed list. Retry is safe.
  Future<void> activate(Map<String, dynamic> list, String pinnedOwner) =>
      store.transaction((state) async {
        _requireWriter();
        final b = protocolMap(list['body']);
        exact(list, ['body', 'signer', 'signature']);
        if (list['signer'] != 'owner' ||
            b['owner_key'] != pinnedOwner ||
            b['binding'] != store.binding ||
            !await verifySignature(pinnedOwner, [
              ...domain('device-list'),
              ...canonical({'body': b, 'signer': 'owner'}),
            ], list['signature'])) {
          protocolFail('untrusted_signer');
        }
        final device = (b['devices'] as List).singleWhere(
          (d) => d['id'] == state['endpoint'],
        );
        if (device['key_id'] == state['keyId']) return;
        final staged = state['staged'];
        if (staged == null ||
            staged['keyId'] != device['key_id'] ||
            staged['proposal']['body']['enc_key'] != device['enc_key'] ||
            staged['proposal']['body']['next_epoch'] != b['epoch'] ||
            staged['proposal']['body']['previous'] != b['previous']) {
          protocolFail('invalid_key');
        }
        state['encryption'] = staged['seed'];
        state['keyId'] = staged['keyId'];
        state.remove('staged');
      });

  Future<void> cancelRotation(String planId, {bool onlyIfMatching = false}) =>
      store.transaction((state) async {
        _requireWriter();
        if (state['staged'] != null &&
            state['staged']['proposal']['body']['plan_id'] != planId) {
          if (onlyIfMatching) return;
          protocolFail('revision_conflict');
        }
        state.remove('staged');
      });

  /// Historical evidence may be sealed to this exact plan's saved proposal.
  Future<HpkeRecipient> stagedRecipient(String planId) => _read((state) async {
    final staged = state['staged'];
    if (staged == null || staged['proposal']['body']['plan_id'] != planId) {
      protocolFail('invalid_key');
    }
    final publicKey = unhex(staged['proposal']['body']['enc_key']);
    return HpkeRecipient(
      publicKey: publicKey,
      agree: (remote) => _read((s) async {
        final current = s['staged'];
        if (current == null ||
            current['proposal']['body']['plan_id'] != planId ||
            current['proposal']['body']['enc_key'] != hex(publicKey)) {
          protocolFail('invalid_key');
        }
        final pair = await X25519().newKeyPairFromSeed(
          base64Decode(current['seed']),
        );
        try {
          return (await X25519().sharedSecretKey(
            keyPair: pair,
            remotePublicKey: SimplePublicKey(remote, type: KeyPairType.x25519),
          )).extractBytes();
        } finally {
          pair.destroy();
        }
      }),
    );
  });

  /// Wipe after quiescing foreground writers. Backup restore must use fresh keys.
  Future<void> retire() {
    _requireWriter();
    return store.retire();
  }

  List<int> _seed(Map<String, dynamic> state, String field) {
    if (state['retired'] == true || state[field] is! String) {
      protocolFail('invalid_key');
    }
    final seed = base64Decode(state[field] as String);
    if (seed.length != 32) protocolFail('invalid_key');
    return seed;
  }
}

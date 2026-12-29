// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_protocol.dart';

final Map<String, dynamic> vector =
    jsonDecode(
          File(
            'test/fixtures/protocol/desktop-stream-v1.json',
          ).readAsStringSync(),
        )
        as Map<String, dynamic>;
DesktopContext get context =>
    DesktopContext.fromJson(vector['context'] as Map<String, dynamic>);
List<int> get setupBytes => canonical(vector['setup']);
Future<HpkeRecipient> recipient() =>
    HpkeRecipient.fromSeed(unhex(vector['seeds']['phone_enc'] as String));
Future<List<int>> signPhone(List<int> data) => signSeed('phone_sign', data);
Future<List<int>> signSeed(String name, List<int> data) async {
  final pair = await Ed25519().newKeyPairFromSeed(
    unhex(vector['seeds'][name] as String),
  );
  try {
    return (await Ed25519().sign(data, keyPair: pair)).bytes;
  } finally {
    pair.destroy();
  }
}

Future<DesktopCipher> cipher() async {
  final s = DesktopSetup.decode(setupBytes, context);
  final key = await s.unwrap(context, await recipient());
  try {
    return await DesktopCipher.create(s, key);
  } finally {
    key.fillRange(0, key.length, 0);
  }
}

Future<List<int>> makeSetup(int generation, {bool control = false}) async {
  final body = Map<String, dynamic>.from(vector['setup']['body'] as Map);
  body['session_epoch'] = generation;
  body['stream_id'] = generation.toRadixString(16).padLeft(32, '0');
  body['mode'] = control ? 'control' : 'watch';
  final wrapped = await hpkeSeal(
    unhex(vector['context']['phone']['enc_key'] as String),
    [...desktopDomain('wrap'), ...await sha256(canonical(body))],
    canonical(body),
    unhex(vector['seeds']['stream_key'] as String),
  );
  final unsigned = {
    'body': body,
    'wrap': {'enc': hex(wrapped.enc), 'ct': hex(wrapped.ct)},
  };
  return canonical({
    ...unsigned,
    'signature': hex(
      await signSeed('connector_sign', [
        ...desktopDomain('setup'),
        ...canonical(unsigned),
      ]),
    ),
  });
}

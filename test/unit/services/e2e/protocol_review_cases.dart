// SPDX-License-Identifier: MIT
part of 'protocol_vectors_test.dart';

Future<Object?> _contractCase(
  Map<String, dynamic> v,
  Map<String, dynamic> list,
) async {
  final x = protocolMap(v['input']);
  switch (v['kind']) {
    case 'approval':
      var p = PromptStore();
      p.publish(protocolMap(x['review']), x['version']);
      for (final e in x['edits']) {
        p.publish(protocolMap(e['review']), e['version']);
      }
      p = PromptStore.fromJson(_reload(p.toJson()));
      final result = p.accept(protocolMap(x['answer']));
      p = PromptStore.fromJson(_reload(p.toJson()));
      if (x['again'] == true) {
        p.accept({...protocolMap(x['answer']), 'answerId': 'other'});
      }
      return result;
    case 'recovery':
      final c = await _reviewClient();
      await c.installList(list, list['body']['owner_key']);
      await _reviewStore().transaction((s) async {
        s['recovery'] = x['seen'];
      });
      final result = await c.recovery(protocolMap(x['hint']));
      expect(await c.recovery(protocolMap(x['hint'])), 'duplicate');
      expect(
        await (await _reviewClient()).recovery(protocolMap(x['hint'])),
        'duplicate',
      );
      return result;
    case 'recovery_exchange':
      final c = await _reviewClient();
      await c.installList(list, list['body']['owner_key']);
      final results = <String>[];
      for (final frame in x['frames']) {
        final result = await (await _reviewClient()).recoveryExchange(
          protocolMap(frame),
        );
        results.add(result);
        expect(await c.recoveryExchange(protocolMap(frame)), 'duplicate');
        expect(
          await (await _reviewClient()).recoveryExchange(protocolMap(frame)),
          'duplicate',
        );
      }
      return results;
    case 'continuation':
      return continuationStrategy(x['strategy']);
    case 'restore':
      return restoreAllowed(
        protocolMap(x['checkpoint']),
        protocolMap(x['restored']),
      );
    case 'scope':
      return scopedSender(
        x['sender'],
        protocolMap(x['scope']),
        protocolMap(x['mapping']),
      );
    case 'preview':
      final p = PreviewCache(), seq = x['seq'] as int? ?? 2;
      p.preview(seq, x['payload']);
      if (x['foreground'] == true) p.foreground(seq, x['payload']);
      return {
        'through': p.through,
        'appAck': p.appAck,
        'cached': p.cache.containsKey(seq),
      };
    case 'budget':
      final b = WorkBudget();
      return [
        for (final c in x['calls'])
          if (c['fail'] == true)
            (() {
              b.failed(c['now']);
              return true;
            })()
          else
            b.take(c['now'], c['hint'], c['fetch'], c['checks'], c['decrypt']),
      ];
    case 'cleanup':
      return pairCleanup(x['state'], x['secret']);
    case 'blob':
      final c = await _reviewClient();
      await _reviewStore().transaction((s) async {
        s['blobNonces'] = {x['session']['id'] as String: x['used']};
      });
      Future<String> check(ProtocolClient client) => client.authorizeBlob(
        protocolMap(x['proof']),
        protocolMap(x['session']),
        protocolMap(x['request']),
        x['pk'],
        x['now'],
      );
      final result = await check(c);
      final refused = throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'code',
          'unauthenticated',
        ),
      );
      await expectLater(check(c), refused);
      await expectLater(check(await _reviewClient()), refused);
      return result;
    case 'membership_prepare':
      final p = MembershipPrepares();
      return [
        for (final c in x['calls'])
          if (c['cancel'] == true)
            (() {
              p.cancel(c['plan_id']);
              return 'cancelled';
            })()
          else
            p.prepare(protocolMap(c['request']), c['plan_id']),
      ];
    case 'membership':
      final p = MembershipPlan(protocolMap(x['plan']));
      if (x['cancel'] == true) p.cancel(x['plan']['plan_id']);
      return [for (final c in x['commits']) p.commit(c['plan_id'], c['hash'])];
    case 'media_identity':
      final m = MediaIntents();
      return [for (final i in x['intents']) m.accept(protocolMap(i))];
  }
  protocolFail('invalid_shape');
}

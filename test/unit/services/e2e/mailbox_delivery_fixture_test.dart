// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';

import '../../../helpers/mailbox_delivery_fixture.dart';

void main() {
  Map<String, dynamic> fetch({int epoch = 1, String sender = 'connector'}) => {
    'type': 'fetch',
    'epoch': epoch,
    'sender': sender,
    'after': 0,
    'limit': 32,
  };
  Map<String, dynamic> batch(List<int> seqs) => {
    'type': 'batch',
    'envelopes': [
      for (final seq in seqs)
        {
          'header': {'seq': seq},
        },
    ],
    'more': false,
  };
  Map<String, dynamic> erase(
    int through, {
    int epoch = 1,
    String sender = 'connector',
  }) => {'type': 'erase', 'epoch': epoch, 'sender': sender, 'through': through};

  test('fetch retains copies until Erase; exact Erase retry is safe', () {
    final delivery = MailboxDeliveryFixture();
    final retained = batch([1, 2, 3]);
    expect(delivery.batch(fetch(), retained), retained);
    expect(delivery.batch(fetch(), retained), retained);
    expect(delivery.erasedThrough, isEmpty);
    expect(delivery.erase(erase(2)), {'type': 'erased'});
    expect(delivery.erase(erase(2)), {'type': 'erased'});
    expect(delivery.batch(fetch(), retained), batch([3]));
    expect(delivery.erase(erase(3)), {'type': 'erased'});
    expect(delivery.batch(fetch(), retained), batch([]));
  });

  test('Erase cannot regress or exceed fetched sequence', () {
    final delivery = MailboxDeliveryFixture();
    delivery.batch(fetch(), batch([1, 2]));
    delivery.erase(erase(1));
    expect(() => delivery.erase(erase(0)), throwsA(isA<TestFailure>()));
    expect(() => delivery.erase(erase(3)), throwsA(isA<TestFailure>()));
    expect(delivery.erasedThrough, {'1:connector': 1});
    expect(delivery.erase(erase(2)), {'type': 'erased'});
  });

  test('fetched and erased cursors are isolated by epoch and sender', () {
    final delivery = MailboxDeliveryFixture();
    delivery.batch(fetch(), batch([1, 2]));
    delivery.erase(erase(2));
    for (final other in [fetch(epoch: 2), fetch(sender: 'other')]) {
      final request = erase(
        1,
        epoch: other['epoch'] as int,
        sender: other['sender'] as String,
      );
      expect(() => delivery.erase(request), throwsA(isA<TestFailure>()));
      expect(delivery.batch(other, batch([1])), batch([1]));
      expect(delivery.erase(request), {'type': 'erased'});
      expect(delivery.batch(other, batch([1])), batch([]));
    }
    expect(delivery.erasedThrough, {
      '1:connector': 2,
      '2:connector': 1,
      '1:other': 1,
    });
  });
}

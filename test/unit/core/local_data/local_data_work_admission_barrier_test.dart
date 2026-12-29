// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';

void main() {
  final identity = LocalDataIdentity.authenticated('user-a');
  final otherIdentity = LocalDataIdentity.authenticated('user-b');

  Matcher blockedWith(LocalDataWorkAdmissionReason reason) => throwsA(
    isA<LocalDataWorkAdmissionException>()
        .having((error) => error.reason, 'reason', reason)
        .having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.localDataWorkAdmissionBlocked,
        )
        .having(
          (error) => error.fields['admissionReason']?.encoded,
          'admissionReason field',
          reason.token,
        ),
  );

  test('requireGeneration reports a foreign identity as identity mismatch', () {
    final barrier = LocalDataWorkAdmissionBarrier(identity);
    final generation = barrier.captureGeneration(identity);

    expect(
      () => barrier.requireGeneration(otherIdentity, generation),
      blockedWith(LocalDataWorkAdmissionReason.identityMismatch),
    );
  });

  test(
    'requireGeneration reports a reopened graph as generation mismatch',
    () async {
      final barrier = LocalDataWorkAdmissionBarrier(identity);
      final generation = barrier.captureGeneration(identity);
      await barrier.closeAndWait();
      barrier.open(identity);

      expect(
        () => barrier.requireGeneration(identity, generation),
        blockedWith(LocalDataWorkAdmissionReason.generationMismatch),
      );
    },
  );

  test('waitForOpen ends with the cutover it was captured in', () async {
    final barrier = LocalDataWorkAdmissionBarrier(identity);
    await barrier.waitForOpen(barrier.graphGeneration);

    await barrier.closeAndWait();
    final generation = barrier.graphGeneration;
    var ended = false;
    final waiting = barrier.waitForOpen(generation).then((_) => ended = true);
    await pumpEventQueue();
    expect(ended, isFalse);

    barrier.open(otherIdentity);
    await waiting;
    // The wait admits nothing by itself.
    expect(
      () => barrier.requireGeneration(identity, generation),
      blockedWith(LocalDataWorkAdmissionReason.identityMismatch),
    );
    await barrier.closeAndWait();
    await barrier.waitForOpen(generation);
  });

  test('requireGeneration reports a closed barrier as closed', () async {
    final barrier = LocalDataWorkAdmissionBarrier(identity);
    final generation = barrier.captureGeneration(identity);
    await barrier.closeAndWait();

    expect(
      () => barrier.requireGeneration(identity, generation),
      blockedWith(LocalDataWorkAdmissionReason.closed),
    );
    expect(
      () => barrier.requireGeneration(otherIdentity, barrier.graphGeneration),
      blockedWith(LocalDataWorkAdmissionReason.closed),
    );
  });

  test('acquire tells a closed barrier from a foreign identity', () async {
    final barrier = LocalDataWorkAdmissionBarrier(identity);

    expect(
      () => barrier.acquire(otherIdentity),
      blockedWith(LocalDataWorkAdmissionReason.identityMismatch),
    );

    await barrier.closeAndWait();

    expect(
      () => barrier.acquire(identity),
      blockedWith(LocalDataWorkAdmissionReason.closed),
    );
    expect(
      () => barrier.addCloseHook(() async {}),
      blockedWith(LocalDataWorkAdmissionReason.closed),
    );
  });

  test('throw sites outside the barrier stay unspecified and fieldless', () {
    const error = LocalDataWorkAdmissionException();

    expect(error.reason, LocalDataWorkAdmissionReason.unspecified);
    expect(error.fields, isEmpty);
  });
}

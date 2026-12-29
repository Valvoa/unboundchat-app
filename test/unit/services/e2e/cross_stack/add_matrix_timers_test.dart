// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';

import 'add_matrix.dart';

void main() {
  test(
    'timer observer distinguishes an active production read from a closed one',
    () {
      final timers = MatrixTimers();
      final refresh = timers.side(
        'owner',
        () => AddCodeRefresh(refresh: () async {}, side: 'owner')..start(),
      );
      expect(timers.active('owner'), 1);
      expect(timers.active('joiner'), 0);
      refresh.close();
      expect(timers.active('owner'), 0);
    },
  );
}

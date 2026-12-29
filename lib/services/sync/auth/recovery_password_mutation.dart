// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../storage/secure_supabase_auth_storage.dart';

/// Updates the recovery user without letting GoTrue apply the response to the
/// live shared session. This client is isolated on native targets.
Future<User?> updateRecoveryPassword(
  SupabaseClient shared, {
  required String serializedSession,
  required String password,
  required void Function() beforeDispatch,
}) async {
  const restSuffix = '/rest/v1';
  final transport = requireSupabaseAuthTransport(shared);
  final restUrl = shared.rest.url;
  if (!restUrl.endsWith(restSuffix)) {
    throw StateError('Unexpected recovery transport URL');
  }
  final authUrl = restUrl.replaceRange(
    restUrl.length - restSuffix.length,
    restUrl.length,
    '/auth/v1',
  );
  final auth = GoTrueClient(
    url: authUrl,
    headers: {...shared.auth.headers},
    httpClient: transport,
    autoRefreshToken: false,
    asyncStorage: null,
  );
  try {
    await auth.setInitialSession(serializedSession);
    beforeDispatch();
    return (await auth.updateUser(UserAttributes(password: password))).user;
  } finally {
    auth.dispose();
  }
}

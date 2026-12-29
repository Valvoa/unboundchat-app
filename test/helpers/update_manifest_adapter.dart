// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

class UpdateManifestAdapter implements HttpClientAdapter {
  UpdateManifestAdapter({this.minimum, this.newer = true});
  final String? minimum;
  final bool newer;
  int requests = 0;
  Future<ResponseBody>? pendingResponse;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    if (pendingResponse != null) return pendingResponse!;
    return ResponseBody.fromString(
      jsonEncode({
        'version': newer ? '1.1.0' : '1.0.0',
        'build_number': newer ? 2 : 1,
        'download_url': 'https://unboundchat.net/download',
        'android_min_version': minimum,
      }),
      200,
    );
  }

  @override
  void close({bool force = false}) {}
}

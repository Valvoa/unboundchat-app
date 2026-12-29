// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Networkless target for the explicit .scheduleprobe diagnostic application.
void main() => WidgetsFlutterBinding.ensureInitialized();

/// Uses the shipped headless protocol; no account, ledger, provider or paid work.
@pragma('vm:entry-point')
Future<void> scheduleProbeHeadlessMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  const schedule = MethodChannel('com.marko.unboundchat/agent_schedule');
  const probe = MethodChannel('com.marko.unboundchat/schedule_probe');
  Future<bool> admitted(String method) async {
    try {
      await schedule.invokeMethod<void>(
        method,
        method == 'complete' ? <String, Object>{'success': true} : null,
      );
      return true;
    } on PlatformException catch (error) {
      if (error.code != 'schedule_stopped') {
        rethrow;
      }
      return false;
    }
  }

  probe.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'finish':
        await admitted('complete');
        return null;
      case 'lateCalls':
        final complete = await admitted('complete');
        final register = await admitted('register');
        await probe.invokeMethod<void>('lateCalls', <String, Object>{
          'complete': complete,
          'register': register,
        });
        return null;
      case 'timeZone':
      case 'register':
      case 'unregister':
        final value = await schedule.invokeMethod<Object?>(call.method);
        await probe.invokeMethod<void>('route', <String, Object?>{
          'method': call.method,
          'timeZone': value is String ? value : null,
        });
        return null;
      default:
        throw PlatformException(code: 'probe_command_refused');
    }
  });
  await probe.invokeMethod<void>('entered');
}

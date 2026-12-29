// SPDX-License-Identifier: MIT
// Build with flutter build linux --debug --target=tool/linux/native_probe.dart.
// Run only in a disposable desktop session; it writes synthetic clipboard/audio.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pdf/widgets.dart' as pdf;
import 'package:sqlite3/sqlite3.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/services/agent/browser/browser_page_script.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';
import 'package:unboundchat/services/voice/text_to_speech_service.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdfrx.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: Text('Linux native checks'))));
  final reportPath = Platform.environment['UNBOUND_LINUX_PROBE_REPORT'];
  if (!Platform.isLinux || reportPath == null) exit(2);
  final results = <String, Object>{};
  Future<void> check(String name, Future<void> Function() run) async {
    try {
      await run().timeout(const Duration(seconds: 40));
      results[name] = 'passed';
    } catch (error) {
      // Only type names are reported; native replies and user data are excluded.
      results[name] = {
        'result': 'failed',
        'errorType': error.runtimeType.toString(),
      };
    }
  }

  final temporary = await Directory.systemTemp.createTemp(
    'unbound-native-proof-',
  );
  try {
    await check('packageInfo', () async {
      require((await PackageInfo.fromPlatform()).version.isNotEmpty);
    });
    await check('keyringAndEncryptedDatabase', () async {
      const storage = FlutterSecureStorage();
      final name = 'unbound_probe_${DateTime.now().microsecondsSinceEpoch}';
      final key = List.filled(32, '42').join();
      try {
        await storage.write(key: name, value: key);
        require(await storage.read(key: name) == key);
        final file = File('${temporary.path}/encrypted.db');
        final database = sqlite3.open(file.path);
        try {
          unlockSqlCipherDatabase(database, key);
          database.execute('CREATE TABLE probe (id INTEGER)');
          database.execute('INSERT INTO probe VALUES (42)');
        } finally {
          database.close();
        }
        require(
          !utf8
              .decode(
                (await file.readAsBytes()).take(16).toList(),
                allowMalformed: true,
              )
              .startsWith('SQLite format 3'),
        );
        final reopened = sqlite3.open(file.path);
        try {
          unlockSqlCipherDatabase(reopened, (await storage.read(key: name))!);
          require(reopened.select('SELECT id FROM probe').single['id'] == 42);
        } finally {
          reopened.close();
        }
        require(
          !await const SqlCipherDatabaseDriver().canReadEncrypted(
            file,
            List.filled(32, '24').join(),
          ),
        );
      } finally {
        await storage.delete(key: name);
      }
    });
    await check('clipboard', () async {
      await Clipboard.setData(
        const ClipboardData(text: 'synthetic native check'),
      );
      require(
        (await Clipboard.getData(Clipboard.kTextPlain))?.text ==
            'synthetic native check',
      );
      await Clipboard.setData(const ClipboardData(text: ''));
    });
    await check('pdfRaster', () async {
      // The shipped preview engine, so this proves the bundled
      // lib/libpdfium.so loads and draws, not just that a plugin answers.
      final source = pdf.Document()
        ..addPage(pdf.Page(build: (_) => pdf.Text('Synthetic PDF')));
      final document = await const PdfrxMediaPreviewPdfEngine().open(
        await source.save(),
      );
      try {
        require(document.pageCount == 1);
        final page = await document.rasterPage(0);
        require(page != null && page.width > 0);
        try {
          final png = await page!.toByteData(format: ImageByteFormat.png);
          require(png != null && png.lengthInBytes > 100);
        } finally {
          page?.dispose();
        }
      } finally {
        await document.dispose();
      }
    });
    await check('offlineSpeechAndRecording', () async {
      final speech = TextToSpeechService();
      final recorder = AudioRecorderService(
        temporaryDirectoryProvider: () async => temporary,
      );
      try {
        await speech.initialize();
        require(speech.isAvailable);
        final voices = await speech.getVoices();
        require(voices.isNotEmpty);
        final english = voices.firstWhere((voice) => voice.locale == 'en-US');
        await speech.setVoice(english.name, english.locale);
        await speech.setSpeechRate(0.5);
        await speech.setPitch(1);
        await speech.setVolume(1);
        require(await recorder.startRecording());
        await speech.speak('This is a synthetic offline speech check.');
        while (speech.isSpeaking) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        final recording = await recorder.stopRecording();
        require(recording != null && await File(recording).length() > 1000);
        await File(recording!).copy('$reportPath.wav');
        await speech.speak(
          List.filled(30, 'This speech will be stopped.').join(' '),
        );
        await speech.pause();
        await speech.stop();
        require(!speech.isSpeaking);
      } finally {
        recorder.dispose();
        speech.dispose();
      }
    });
    await check('packagedBrowser', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = server.listen((request) {
        request.response.headers.contentType = ContentType.html;
        request.response.write(
          '<title>Native browser</title><label>Name<input name="name"></label>',
        );
        unawaited(request.response.close());
      });
      final paths = PlaywrightBrowserPaths.bundled();
      final browser = PlaywrightBrowserProcess(
        paths: paths,
        authorize: (url, {required navigation}) async =>
            Uri.parse(url).host == '127.0.0.1' &&
                Uri.parse(url).port == server.port
            ? null
            : 'blocked_url_host',
      );
      try {
        final bridge = BrowserPageBridgeScript(
          contentWorld: ContentWorld.world(name: 'unboundAgent'),
        );
        await browser.request('initialize', {
          'browserExecutable': paths.chromium,
          'bridgeName': bridge.bridgeName,
          'bridgeSource': bridge.initializerSource,
          'width': 1280,
          'height': 2200,
        });
        final navigation =
            await browser.request('navigate', {
                  'url': 'http://127.0.0.1:${server.port}/',
                })
                as Map;
        require(navigation['title'] == 'Native browser');
        require(
          base64Decode(await browser.request('screenshot') as String).length >
              100,
        );
      } finally {
        await browser.close();
        await requests.cancel();
        await server.close(force: true);
      }
    });
  } finally {
    await temporary.delete(recursive: true);
    await File(reportPath).writeAsString('${jsonEncode(results)}\n');
  }
  exit(results.values.every((value) => value == 'passed') ? 0 : 1);
}

void require(bool condition) {
  if (!condition) throw StateError('Native check failed.');
}

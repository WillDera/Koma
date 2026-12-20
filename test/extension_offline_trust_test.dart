import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:isar_community/isar.dart';
import 'package:koma/core/isar/isar.dart' show openIsarInMemory;
import 'package:koma/core/models/extension_repo.dart';
import 'package:koma/core/models/extension_source.dart';
import 'package:koma/core/repositories/repositories.dart';
import 'package:koma/core/services/extension_manager.dart';
import 'package:koma/core/services/keiyoushi_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _apkFingerprint =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _repoKey = _apkFingerprint;
const _rotatedKey =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _repoUrl = 'https://repo.example/index.min.json';

const _systemChannel = MethodChannel('com.koma.koma/system');
const _dalvikChannel = MethodChannel('eu.kanade.tachiyomi/keiyoushi');

/// Point Isar at the macOS dylib shipped in isar_community_flutter_libs.
Future<void> _initIsarCore() async {
  final cacheRoot =
      Platform.environment['PUB_CACHE'] ??
      '${Platform.environment['HOME']}/.pub-cache';
  final dylib = File(
    '$cacheRoot/hosted/pub.dev/'
    'isar_community_flutter_libs-3.3.2/macos/libisar.dylib',
  );
  await Isar.initializeIsarCore(libraries: {Abi.current(): dylib.path});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Isar isar;
  late Repositories repos;
  late Directory tmp;
  late String apkPath;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('koma_ext_trust_');
    apkPath = '${tmp.path}/ext.apk';
    await File(apkPath).writeAsString('apk');
    await _initIsarCore();
    isar = await openIsarInMemory();
    repos = Repositories(isar);

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_systemChannel, (call) async {
      if (call.method == 'getApkSigningInfo') {
        return <String, dynamic>{
          'packageName': 'eu.example.pkg',
          'versionName': '1.0.0',
          'versionCode': 1,
          'signatures': [_apkFingerprint],
        };
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_dalvikChannel, (call) async => null);
  });

  tearDown(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_systemChannel, null);
    messenger.setMockMethodCallHandler(_dalvikChannel, null);
    await isar.close(deleteFromDisk: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> seedRepoAndSource() async {
    await repos.extensions.insertExtensionRepo(
      ExtensionRepo(name: 'Test repo', url: _repoUrl, signingKey: _repoKey),
    );
    await repos.extensions.insertExtensionSource(
      ExtensionSource(
        id: '42',
        sourceId: 'source-hex',
        name: 'Test source',
        version: '1.0.0',
        lang: 'en',
        apkPath: apkPath,
        className: 'eu.example.Source',
        repoUrl: _repoUrl,
        pkgName: 'eu.example.pkg',
        versionCode: 1,
        signatureHash: _apkFingerprint,
        isActive: true,
      ),
    );
  }

  test(
    'offline key refresh keeps the stored repo key and active repo-signed source',
    () async {
      await seedRepoAndSource();
      final client = MockClient(
        (request) async => http.Response('offline', 503),
      );
      final manager = ExtensionManager(
        repos,
        KeiyoushiService(),
        httpClient: client,
      );

      expect(await manager.refreshRepoSigningKeys(), isFalse);
      final repoAfterRefresh = await repos.extensions.getExtensionRepos();
      expect(repoAfterRefresh.single.signingKey, _repoKey);

      expect(await manager.reconcileTrust(), 0);
      final sourcesAfterTrust = await repos.extensions
          .getInstalledExtensions();
      expect(sourcesAfterTrust.single.isActive, isTrue);
      final repoAfterTrust = await repos.extensions.getExtensionRepos();
      expect(repoAfterTrust.single.signingKey, _repoKey);
    },
  );

  test('online refresh with a new repo key demotes an untrusted source', () async {
    await seedRepoAndSource();
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/repo.json')) {
        return http.Response(
          jsonEncode({
            'meta': {'signingKeyFingerprint': _rotatedKey},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('not found', 404);
    });
    final manager = ExtensionManager(
      repos,
      KeiyoushiService(),
      httpClient: client,
    );

    expect(await manager.reconcileTrust(), 1);
    final sourcesAfterTrust = await repos.extensions.getInstalledExtensions();
    expect(sourcesAfterTrust.single.isActive, isFalse);
    final repoAfterTrust = await repos.extensions.getExtensionRepos();
    expect(repoAfterTrust.single.signingKey, _rotatedKey);
  });
}

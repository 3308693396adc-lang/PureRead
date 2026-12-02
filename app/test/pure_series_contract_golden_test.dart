import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pureread/sync/cloud/cloud_drive_models.dart';
import 'package:pureread/sync/cloud/pure_cloud_drive_client.dart';

Directory _resolveGoldenFixturesDir() {
  final envExplicit = Platform.environment['PURE_SERIES_GOLDEN_DIR'];
  if (envExplicit != null && Directory(envExplicit).existsSync()) {
    return Directory(envExplicit);
  }
  final envRoot = Platform.environment['PURE_SERIES_ROOT'];
  if (envRoot != null) {
    final c = Directory(p.join(envRoot, 'contracts', 'golden_fixtures'));
    if (c.existsSync()) return c;
  }
  final candidates = <String>[
    p.join(Directory.current.path, '..', '..', 'contracts', 'golden_fixtures'),
    p.join(Directory.current.path, '..', 'contracts', 'golden_fixtures'),
    p.join(Directory.current.path, '..', '.governance', 'contracts', 'golden_fixtures'),
    p.join(Directory.current.path, '.governance', 'contracts', 'golden_fixtures'),
    r'F:\Pure series\contracts\golden_fixtures',
  ];
  for (final cand in candidates) {
    final dir = Directory(cand);
    if (dir.existsSync()) return dir;
  }
  throw StateError('无法定位共享 Golden Fixtures 目录 contracts/golden_fixtures');
}

Map<String, dynamic> _loadGolden(String fileName) {
  final dir = _resolveGoldenFixturesDir();
  final file = File(p.join(dir.path, fileName));
  expect(file.existsSync(), isTrue, reason: 'Golden fixture 必须存在: ${file.path}');
  return Map<String, dynamic>.from(
    jsonDecode(file.readAsStringSync()) as Map,
  );
}

void main() {
  group('Pure Series 跨端契约 Golden 消费校验 (PureRead)', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('01_pairing_uri_v3: 解析标准 cgbridge://connect 多通道配对串', () {
      final g = _loadGolden('01_pairing_uri_v3.json');
      final uri = g['pairing_uri'] as String;
      final expected = Map<String, dynamic>.from(g['expected'] as Map);

      final creds = PureCloudPairingCodec.parse(uri);
      expect(creds.provider, equals(CloudDriveProvider.pureCloud));
      expect(creds.endpoint, equals(expected['endpoint']));
      expect(creds.lanEndpoint, equals(expected['lan_endpoint']));
      expect(creds.tsEndpoint, equals(expected['ts_endpoint']));
      expect(creds.localEndpoint, equals(expected['local_endpoint']));
      expect(creds.bridgeToken, equals(expected['token']));
      expect(creds.normalizedPureCloudSyncFolder, equals(expected['pureread_root']));
    });

    test('02/03/04: 真实本地 HTTP 回放校验 /v1/health、/v1/fs/list?refresh=1 与 /v1/sync/watch', () async {
      final healthGolden = _loadGolden('02_health_response_v2.json');
      final fsListGolden = _loadGolden('03_fs_list_refresh_response.json');
      final watchGolden = _loadGolden('04_sync_watch_restart_self_heal.json');
      final watchCases = (watchGolden['cases'] as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();

      final recordedPaths = <String>[];
      final recordedQueries = <Map<String, String>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        recordedPaths.add(req.uri.path);
        recordedQueries.add(Map<String, String>.from(req.uri.queryParameters));
        req.response.headers.contentType = ContentType.json;
        if (req.uri.path == '/v1/health') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode(healthGolden['response']));
        } else if (req.uri.path == '/v1/fs/list') {
          req.response.statusCode = 200;
          req.response.write(jsonEncode(fsListGolden['response']));
        } else if (req.uri.path == '/v1/sync/watch') {
          final sinceRev = int.parse(req.uri.queryParameters['since_rev'] ?? '0');
          final matched = watchCases.firstWhere(
            (c) => (c['since_rev'] as num).toInt() == sinceRev,
            orElse: () => watchCases.first,
          );
          req.response.statusCode = 200;
          req.response.write(jsonEncode(matched['expected_response']));
        } else {
          req.response.statusCode = 404;
          req.response.write(jsonEncode({'ok': false}));
        }
        await req.response.close();
      });

      final baseUrl = 'http://127.0.0.1:${server.port}';
      final client = PureCloudDriveClient(
        credentials: CloudDriveCredentials(
          provider: CloudDriveProvider.pureCloud,
          endpoint: baseUrl,
          localEndpoint: baseUrl,
          bridgeToken: 'cgb_golden_fixture_token_1234567890',
          syncFolder: '/gdrive/Pure Series/PureRead',
        ),
        isWindowsOverride: true,
      );
      addTearDown(client.close);

      final account = await client.verifyAccount();
      expect(account.displayName, isNotEmpty);

      final children = await client.listFolder('/gdrive/Pure Series');
      expect(
        children.map((e) => e.name).toList(),
        equals(['PureNote', 'PureRead', 'PureView']),
      );
      final listReqIdx = recordedPaths.indexOf('/v1/fs/list');
      expect(listReqIdx, greaterThanOrEqualTo(0));
      expect(recordedQueries[listReqIdx]['refresh'], equals('1'));

      final watchRes = await client.watchChanges(sinceRev: 99, timeoutMs: 1000);
      expect(watchRes.changed, isTrue);
      expect(watchRes.revision, equals(5));
      expect(recordedPaths, containsAll(['/v1/health', '/v1/fs/list', '/v1/sync/watch']));
    });

    test('05/08: 历史无空格路径迁移与 PureRead manifest schema v3 契约校验', () {
      final locGolden = _loadGolden('05_cloud_resource_locator_v2.json');
      for (final c in (locGolden['legacy_migration_cases'] as List)) {
        final m = Map<String, dynamic>.from(c as Map);
        final raw = m['raw_path'] as String;
        if (raw.toLowerCase().contains('pureread')) {
          final migrated = migrateLegacySyncFolderPath(
            raw,
            isPureCloud: raw.startsWith('/'),
          );
          expect(migrated, equals(m['expected_migrated']));
        }
      }

      final readGolden = _loadGolden('08_pureread_manifest_v3.json');
      final manifest = Map<String, dynamic>.from(readGolden['manifest'] as Map);
      expect(manifest['schema'], equals(3));
      expect(manifest['revision'], equals(29));
      expect((manifest['tombstones'] as Map)['book_removed_099'], isA<int>());
      final books = Map<String, dynamic>.from(manifest['books'] as Map);
      final medBook = Map<String, dynamic>.from(books['book_med_001'] as Map);
      expect(medBook['hasRemotePdf'], isTrue);
      expect((medBook['pdfSizeBytes'] as num).toInt(), lessThanOrEqualTo(kMaxAutoUploadPdfBytes));
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/backup/data/backup_archive.dart';
import 'package:pomelo/features/backup/data/backup_config.dart';
import 'package:pomelo/features/backup/data/backup_service.dart';
import 'package:pomelo/features/backup/data/webdav_client.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

import 'fake_webdav_server.dart';

/// 把 ApplicationSupport 目录指向临时目录。
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// 备份服务的端到端测试：真实 HTTP 往返 + 真实临时目录。
///
/// 之前 [BackupService] 没有任何测试，而「连续备份」这条最容易出问题的
/// 路径恰恰没被走过——结果「第一次成功、之后每次都报 409」直接漏到了
/// 真机上。这里补上：同一个服务连备两次必须都成功。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late FakeWebDavServer server;
  late LibraryDatabase db;
  late TrackLibraryRepository library;

  setUp(() async {
    // TestWidgetsFlutterBinding 会把所有 HTTP 请求拦成 400（并警告
    // "no network request will actually be made"）。这里要的是真实
    // 到本地 mock 服务器的往返，所以清掉它装的 HttpOverrides。
    HttpOverrides.global = null;
    // 关掉限流的最小间隔，避免测试被节流拖慢。
    WebDavClient.resetThrottleForTest(minInterval: Duration.zero);
    tmp = await Directory.systemTemp.createTemp('pomelo_backup_svc_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    db = LibraryDatabase.memory();
    library = TrackLibraryRepository(db);
    PackageInfo.setMockInitialValues(
      appName: 'pomelo',
      packageName: 'io.github.rangdl.pomelo',
      version: '0.2.4',
      buildNumber: '26',
      buildSignature: '',
    );
    server = FakeWebDavServer('/dav');
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  BackupService service({String? baseUrl}) => BackupService(
    config: BackupConfig(
      baseUrl: baseUrl ?? server.baseUrl,
      username: 'u',
      selectedSections: {BackupSection.favorites.key},
    ),
    password: 'p',
    allowInvalidCertificate: false,
    database: db,
  );

  /// 在本地库写入一项收藏，让每次备份的内容可区分。
  Future<void> seedFavorites(String id) async {
    await library.clearLibrary('favorite');
    await library.save(
      Track(
        id: id,
        title: id,
        artists: const ['歌手'],
        trackSources: [
          TrackSource(id: id, pluginId: 'pm.demo', sourceKey: 'kg'),
        ],
      ),
      kind: 'favorite',
    );
  }

  /// 本地收藏的当前来源 id 列表（用于断言恢复结果）。
  Future<List<String>> localFavoriteSourceIds() async {
    final list = await library.loadLibrary('favorite');
    return [for (final t in list) t.primarySource?.id ?? ''];
  }

  test('连续备份两次都成功，远端只保留最新一份', () async {
    await seedFavorites('first');
    await service().backup();
    expect(server.files.keys, contains('pomelo/pomelo-backup-latest.zip'));

    // 第二次：正式文件已存在。这是真机上必失败的那条路径。
    await seedFavorites('second');
    await service().backup();

    // 远端有且只有正式文件，不该残留 .tmp。
    expect(server.files.keys, ['pomelo/pomelo-backup-latest.zip']);
    // 包是 zip，按分类解出收藏那一份。
    final bundle = BackupArchive.decode(
      server.files['pomelo/pomelo-backup-latest.zip']!,
    );
    final favorites = bundle.typedJsonOf<List>('favorites.json')!;
    // 每条记录是 {id, position, track}，曲目内容在 track 里。
    final record = favorites.single as Map;
    final track = record['track'] as Map;
    final sources = track['trackSources'] as List;
    expect((sources.single as Map)['id'], 'second');
    // 记录带 tracks.id，恢复时原样写回。
    expect(record['id'], isA<int>());
  });

  test('备份 + 恢复往返：远端内容能写回本地', () async {
    await seedFavorites('roundtrip');
    await service().backup();

    // 清空本地，再从远端恢复。
    await library.clearLibrary('favorite');
    await service().restore();

    expect(await localFavoriteSourceIds(), ['roundtrip']);
  });

  test('baseUrl 带不存在的子目录时也能备份（自动建目录）', () async {
    await seedFavorites('subdir');
    await service(baseUrl: '${server.baseUrl}/bak').backup();
    expect(server.dirs, contains('bak'));
    expect(server.dirs, contains('bak/pomelo'));
    expect(server.files.keys, contains('bak/pomelo/pomelo-backup-latest.zip'));
  });

  test('凭据错误时抛可读异常，不会写入任何文件', () async {
    await seedFavorites('nope');
    final bad = BackupService(
      config: BackupConfig(
        baseUrl: server.baseUrl,
        username: 'u',
        selectedSections: {BackupSection.favorites.key},
      ),
      password: 'wrong',
      allowInvalidCertificate: false,
    );
    // 必须确认是「真的 401」而不是被测试环境拦出来的 400——
    // 否则这条用例在任何网络故障下都会假通过。
    await expectLater(
      bad.backup(),
      throwsA(
        isA<WebDavException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
    expect(server.files, isEmpty);
  });

  group('恢复兜底：正式文件缺失时读 .tmp', () {
    /// 造出「覆盖式 MOVE 中断」的中间态：只有 .tmp，没有正式名。
    Future<void> seedTmpOnly(String id) async {
      await seedFavorites(id);
      await service().backup(); // 先正常备份一次拿到合法字节
      final bytes = server.files.remove('pomelo/pomelo-backup-latest.zip')!;
      server.files['pomelo/pomelo-backup-latest.zip.tmp'] = bytes;
    }

    test('只剩 .tmp 时仍能恢复（MOVE 中断不会丢备份）', () async {
      await seedTmpOnly('from-tmp');
      expect(server.files.keys, ['pomelo/pomelo-backup-latest.zip.tmp']);

      // 清空本地，模拟换机 / 重装。
      await library.clearLibrary('favorite');

      await service().restore();

      expect(await localFavoriteSourceIds(), ['from-tmp']);
    });

    test('.tmp 是半截文件时不用它，仍报 404', () async {
      // 中断留下的残缺 JSON：不能当备份恢复进本地。
      server.files['pomelo/pomelo-backup-latest.zip.tmp'] = utf8.encode(
        '{"manifest":{"format":1,"conta',
      );
      await expectLater(
        service().restore(),
        throwsA(
          isA<WebDavException>().having((e) => e.statusCode, 'status', 404),
        ),
      );
    });

    test('两个文件都不存在时报 404', () async {
      await expectLater(
        service().restore(),
        throwsA(
          isA<WebDavException>().having((e) => e.statusCode, 'status', 404),
        ),
      );
    });

    test('hasRemoteBackup 认 .tmp（否则恢复入口会被误禁用）', () async {
      expect(await service().hasRemoteBackup(), isFalse);
      await seedTmpOnly('x');
      expect(await service().hasRemoteBackup(), isTrue);
    });
  });
}

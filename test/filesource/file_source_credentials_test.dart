import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/filesource/data/file_source_config.dart';
import 'package:pomelo/features/filesource/data/file_source_repository.dart';
import 'package:pomelo/features/filesource/data/file_source_secrets.dart';
import 'package:pomelo/features/filesource/domain/file_source.dart';
import 'package:pomelo/features/library/data/database.dart';

/// 可注入的假文件源工厂，用来验证实例缓存与 close 行为。
class _FakeNetworkSource implements FileSource {
  _FakeNetworkSource({
    required this.id,
    required this.rootPath,
    required this.config,
  });

  @override
  final int id;
  @override
  final String rootPath;
  final FileSourceConfig config;

  bool closed = false;

  @override
  FileSourceKind get kind => FileSourceKind.webdav;

  @override
  Stream<FileEntry> list({
    required String path,
    bool recursive = false,
  }) async* {}

  @override
  Future<FileEntry?> stat(String path) async => null;

  @override
  Future<FileRangeStream> openRead(String path, {ByteRange? range}) async =>
      const FileRangeStream(stream: Stream.empty(), totalLength: 0);

  @override
  Future<void> testConnection() async {}

  @override
  Future<void> close() async {
    closed = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LibraryDatabase db;
  late List<_FakeNetworkSource> built;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues(<String, String>{});
    db = LibraryDatabase.memory();
    built = [];
    FileSourceRepository.registerFactory(FileSourceKind.webdav, (row) {
      final source = _FakeNetworkSource(
        id: row.id,
        rootPath: row.rootPath,
        config: FileSourceConfig.parse(row.configJson, rootPath: row.rootPath),
      );
      built.add(source);
      return source;
    });
  });

  tearDown(() async {
    await db.close();
  });

  test('密码写入钥匙串：config_json 不含敏感键，credential_ref 指向钥匙串', () async {
    final repo = FileSourceRepository(db);
    final id = await repo.create(
      kind: FileSourceKind.webdav,
      name: 'NAS',
      rootPath: '/music',
      config: const {'host': 'nas.local', 'password': 'plain-secret'},
      password: 'plain-secret',
    );
    final row = (await repo.getById(id))!;
    expect(row.credentialRef, isNotNull);
    expect(row.credentialRef, contains('file_source_password:'));
    final stored = jsonDecode(row.configJson) as Map;
    expect(stored.containsKey('password'), isFalse);
    expect(row.configJson, isNot(contains('plain-secret')));

    final secrets = FileSourceSecrets();
    expect(await secrets.readPassword(row.credentialRef!), 'plain-secret');

    // openSource 会把钥匙串密码合并回内存配置，工厂能拿到。
    final source = await repo.openSource(row);
    expect((source as _FakeNetworkSource).config.password, 'plain-secret');
    await repo.closeAll();
  });

  test('更新密码会覆盖钥匙串并重建实例；删除文件源会清理凭据', () async {
    final repo = FileSourceRepository(db);
    final id = await repo.create(
      kind: FileSourceKind.webdav,
      name: 'NAS',
      rootPath: '/music',
      config: const {'host': 'nas.local'},
      password: 'old-secret',
    );
    final first = await repo.openSource((await repo.getById(id))!);
    expect((first as _FakeNetworkSource).config.password, 'old-secret');

    await repo.update(id, password: 'new-secret');
    expect(first.closed, isTrue, reason: '更新后应关闭旧实例');

    final second = await repo.openSource((await repo.getById(id))!);
    expect((second as _FakeNetworkSource).config.password, 'new-secret');
    expect(second, isNot(same(first)));

    final row = (await repo.getById(id))!;
    await repo.delete(id);
    expect(second.closed, isTrue, reason: '删除后应关闭缓存实例');
    expect(await FileSourceSecrets().readPassword(row.credentialRef!), isNull);
  });

  test('openSource 相同配置复用同一实例，不重复建连接', () async {
    final repo = FileSourceRepository(db);
    final id = await repo.create(
      kind: FileSourceKind.webdav,
      name: 'NAS',
      rootPath: '/music',
      config: const {'host': 'nas.local'},
      password: 'secret',
    );
    final row = (await repo.getById(id))!;
    final a = await repo.openSource(row);
    final b = await repo.openSource(row);
    expect(identical(a, b), isTrue);
    expect(built, hasLength(1));

    // 配置变化后重建并关闭旧实例。
    await repo.update(id, config: const {'host': 'nas2.local'});
    final c = await repo.openSource((await repo.getById(id))!);
    expect(identical(a, c), isFalse);
    expect(built, hasLength(2));
    expect(built.first.closed, isTrue);
    await repo.closeAll();
  });

  test('FileSourceConfig.stripSensitive 只剔除敏感键并保留其它配置', () {
    const raw =
        '{"host":"h","password":"p","token":"t","secret":"s",'
        '"apiKey":"k","api_key":"k2","secure":true}';
    final cleaned = jsonDecode(
      FileSourceConfig.stripSensitive(raw),
    ) as Map<String, dynamic>;
    expect(cleaned['host'], 'h');
    expect(cleaned['secure'], isTrue);
    for (final key in FileSourceConfig.sensitiveKeys) {
      expect(cleaned.containsKey(key), isFalse, reason: '应剔除 $key');
    }
  });

  test('损坏的 config_json 原样返回，不抛异常', () {
    expect(FileSourceConfig.stripSensitive('not-json'), 'not-json');
    expect(FileSourceConfig.stripSensitive(''), '');
  });
}

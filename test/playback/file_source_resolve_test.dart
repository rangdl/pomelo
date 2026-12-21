import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/filesource/data/file_source_repository.dart';
import 'package:pomelo/features/filesource/domain/file_source.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 文件源来源在选源阶段的解析：
/// - 文件源可达 → 返回带 fileSourceId/filePath/startMs 的 ResolvedSource；
/// - 文件源不可达/被禁用 → 不返回该来源（继续尝试其它来源，没有则抛错）；
/// - 多个文件源来源按 priority 顺序尝试。
void main() {
  late LibraryDatabase db;
  late ProviderContainer container;
  late SourceResolver resolver;
  late Directory dir;

  setUp(() async {
    db = LibraryDatabase.memory();
    dir = await Directory.systemTemp.createTemp('pomelo_fs_resolve_');
    await File('${dir.path}/song.flac').writeAsBytes([1, 2, 3, 4]);
    container = ProviderContainer(
      overrides: [libraryDatabaseProvider.overrideWithValue(db)],
    );
    resolver = container.read(Provider((ref) => SourceResolver(ref)));
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  Future<PluginRepository> emptyRepo() async {
    PluginRepository.attachDatabase(db);
    PluginRepository.resetInstance();
    final repo = await PluginRepository.open();
    PluginRepository.resetInstance();
    return repo;
  }

  test('文件源可达：返回文件源解析结果（含 CUE 区间）', () async {
    final repo = FileSourceRepository(db);
    final sourceId = await repo.create(
      kind: FileSourceKind.local,
      name: '测试目录',
      rootPath: dir.path,
    );
    final item = Track(
      title: '晴天',
      trackSources: [
        TrackSource(
          id: 'song.flac',
          originKind: kOriginKindFile,
          fileSourceId: sourceId,
          filePath: 'song.flac',
          originKey: 'file:song.flac',
          startMs: 1000,
          endMs: 5000,
        ),
      ],
    );

    final resolved = await resolver.resolve(await emptyRepo(), item);
    expect(resolved.isFileSource, isTrue);
    expect(resolved.fileSourceId, sourceId);
    expect(resolved.filePath, 'song.flac');
    expect(resolved.startMs, 1000);
    expect(resolved.endMs, 5000);
    expect(resolved.url, '');
  });

  test('文件源不可达：不返回该来源，没有其它可用来源时抛错', () async {
    final repo = FileSourceRepository(db);
    final sourceId = await repo.create(
      kind: FileSourceKind.local,
      name: '测试目录',
      rootPath: dir.path,
    );
    final item = Track(
      title: '不存在',
      trackSources: [
        TrackSource(
          id: 'missing.flac',
          originKind: kOriginKindFile,
          fileSourceId: sourceId,
          filePath: 'missing.flac',
          originKey: 'file:missing.flac',
        ),
      ],
    );

    await expectLater(
      resolver.resolve(await emptyRepo(), item),
      throwsA(isA<StateError>()),
    );
  });

  test('文件源被禁用：视为不可用', () async {
    final repo = FileSourceRepository(db);
    final sourceId = await repo.create(
      kind: FileSourceKind.local,
      name: '测试目录',
      rootPath: dir.path,
    );
    await repo.update(sourceId, enabled: false);
    final item = Track(
      title: '晴天',
      trackSources: [
        TrackSource(
          id: 'song.flac',
          originKind: kOriginKindFile,
          fileSourceId: sourceId,
          filePath: 'song.flac',
          originKey: 'file:song.flac',
        ),
      ],
    );

    await expectLater(
      resolver.resolve(await emptyRepo(), item),
      throwsA(isA<StateError>()),
    );
  });
}

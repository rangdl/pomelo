import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/playback/application/queue_library_linker.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

Track track(String sourceId, {String title = '歌'}) => Track(
  title: title,
  artists: const ['歌手'],
  trackSources: [
    TrackSource(id: sourceId, pluginId: 'pm.demo', sourceKey: 'kg'),
  ],
);

void main() {
  late LibraryDatabase db;
  late TrackLibraryRepository repo;

  setUp(() {
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
  });

  tearDown(() => db.close());

  test('入队关联：媒体库已有曲目时替换为本地实体', () async {
    final saved = await repo.save(track('a', title: '库里的名字'));
    final linker = QueueLibraryLinker(repo);
    final linked = await linker.link([track('a', title: '搜索结果名字')]);
    expect(linked.single.id, saved.track.id);
    expect(linked.single.title, '库里的名字');
  });

  test('入队关联：媒体库没有时保留原曲目且 id 为空', () async {
    final linker = QueueLibraryLinker(repo);
    final linked = await linker.link([track('b')]);
    expect(linked.single.id, isNull);
    expect(linked.single.title, '歌');
  });

  test('播放入库：ensureSaved 写入媒体库并返回本地实体', () async {
    final linker = QueueLibraryLinker(repo);
    final saved = await linker.ensureSaved(track('c'));
    expect(saved?.id, isNotNull);
    final loaded = await repo.loadTrack(saved!.id!);
    expect(loaded?.primarySource?.id, 'c');
  });
}

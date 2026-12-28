import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/lyric_repository.dart';
import 'package:pomelo/features/playback/presentation/lyric_offset_actions.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/settings/lyric_offset.dart';

/// 可控的全局偏移。
class _FixedLyricOffset extends LyricOffsetNotifier {
  _FixedLyricOffset(this.value);

  int value;

  @override
  int build() => value;
}

/// 固定当前播放曲目。
class _FixedNowPlaying extends NowPlaying {
  _FixedNowPlaying(this.initial);

  final Track? initial;

  @override
  Track? build() => initial;
}

void main() {
  late LibraryDatabase db;

  setUp(() {
    db = LibraryDatabase.memory();
  });

  tearDown(() => db.close());

  Future<int> seedTrack(int id) async {
    await db
        .into(db.tracks)
        .insert(
          TracksCompanion.insert(
            id: Value(id),
            uid: 'track-$id',
            title: '曲目 $id',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    return id;
  }

  ProviderContainer containerFor(Track? playing, {int globalOffset = 0}) {
    return ProviderContainer(
      overrides: [
        libraryDatabaseProvider.overrideWithValue(db),
        nowPlayingProvider.overrideWith(() => _FixedNowPlaying(playing)),
        lyricOffsetProvider.overrideWith(() => _FixedLyricOffset(globalOffset)),
      ],
    );
  }

  test('effectiveLyricOffsetProvider = 全局偏移 + 当前曲目按曲偏移', () async {
    final trackId = await seedTrack(1);
    final lyrics = LyricRepository(db);
    await lyrics.saveLyric(
      trackId,
      format: 'lrc',
      content: '[00:00.00]晴天',
      source: 'manual',
      offsetMs: 300,
    );
    final track = Track(id: trackId, title: '晴天');
    final container = containerFor(track, globalOffset: 500);
    addTearDown(container.dispose);

    expect(await container.read(trackLyricOffsetProvider(trackId).future), 300);
    expect(container.read(currentTrackLyricOffsetProvider), 300);
    expect(container.read(effectiveLyricOffsetProvider), 800);
  });

  test('没有在播曲目或曲目未入库时按曲偏移为 0', () {
    final container = containerFor(null, globalOffset: -200);
    addTearDown(container.dispose);
    expect(container.read(currentTrackLyricOffsetProvider), 0);
    expect(container.read(effectiveLyricOffsetProvider), -200);
  });

  test('TrackLyricOffsetActions 写入歌词行 offset_ms 并刷新生效偏移', () async {
    final trackId = await seedTrack(1);
    final lyrics = LyricRepository(db);
    await lyrics.saveLyric(
      trackId,
      format: 'lrc',
      content: '[00:00.00]晴天',
      source: 'manual',
    );
    final track = Track(id: trackId, title: '晴天');
    final container = containerFor(track, globalOffset: 500);
    addTearDown(container.dispose);

    await container.read(trackLyricOffsetActionsProvider).set(track, 450);
    expect(await lyrics.activeOffsetMs(trackId), 450);
    await container.read(trackLyricOffsetProvider(trackId).future);
    expect(container.read(effectiveLyricOffsetProvider), 950);
  });

  test('未入库曲目设置按曲偏移：先入库并回写当前曲目 id', () async {
    final item = Track(
      title: '晴天',
      artists: const ['周杰伦'],
      trackSources: const [
        TrackSource(id: 'x1', pluginId: 'pm.kugou', sourceKey: 'kg'),
      ],
    );
    final container = containerFor(item);
    addTearDown(container.dispose);

    await container.read(trackLyricOffsetActionsProvider).set(item, 250);
    final saved = container.read(nowPlayingProvider);
    expect(saved?.id, isNotNull);

    final perTrack = await container.read(
      trackLyricOffsetProvider(saved!.id!).future,
    );
    expect(perTrack, 250);
    expect(container.read(effectiveLyricOffsetProvider), 250);
    // 曲目确实入库，按曲偏移写到歌词占位行。
    final rows = await db.select(db.tracks).get();
    expect(rows, hasLength(1));
    expect(await LyricRepository(db).activeOffsetMs(saved.id!), 250);
  });

  test('按曲偏移夹到合法范围', () async {
    final trackId = await seedTrack(1);
    final track = Track(id: trackId, title: '晴天');
    final container = containerFor(track);
    addTearDown(container.dispose);

    final actions = container.read(trackLyricOffsetActionsProvider);
    await actions.set(track, 999999);
    expect(
      await LyricRepository(db).activeOffsetMs(trackId),
      LyricOffset.maxMs,
    );
    await actions.set(track, -999999);
    expect(
      await LyricRepository(db).activeOffsetMs(trackId),
      LyricOffset.minMs,
    );
  });
}

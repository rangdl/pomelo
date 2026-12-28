import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/search/domain/search_merger.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

Track track({
  required String title,
  required List<String> artists,
  required String pluginId,
  required String id,
  String? sourceKey,
  Duration? duration,
  String album = '',
}) {
  return Track(
    title: title,
    artists: artists,
    album: album,
    duration: duration,
    trackSources: [
      TrackSource(id: id, pluginId: pluginId, sourceKey: sourceKey),
    ],
  );
}

/// 跨音源搜索结果合并去重的纯逻辑单测。
void main() {
  test('同标题+歌手的不同来源合并成一条曲目，挂两条来源', () {
    final merged = mergeTrackResults(const [], [
      track(
        title: '晴天',
        artists: ['周杰伦'],
        pluginId: 'plugin-a',
        id: 'a1',
        duration: const Duration(seconds: 269),
      ),
      track(
        title: '晴天',
        artists: ['周杰伦'],
        pluginId: 'plugin-b',
        id: 'b1',
        duration: const Duration(seconds: 270),
      ),
    ]);

    expect(merged, hasLength(1));
    expect(merged.single.title, '晴天');
    expect(merged.single.trackSources, hasLength(2));
    expect(merged.single.trackSources.map((s) => s.pluginId).toList(), [
      'plugin-a',
      'plugin-b',
    ]);
    // 展示字段保留先出现的那一条。
    expect(merged.single.duration, const Duration(seconds: 269));
  });

  test('标题或歌手不同则不合并', () {
    final merged = mergeTrackResults(const [], [
      track(title: '晴天', artists: ['周杰伦'], pluginId: 'a', id: '1'),
      track(title: '晴天', artists: ['翻唱歌手'], pluginId: 'b', id: '2'),
      track(title: '七里香', artists: ['周杰伦'], pluginId: 'c', id: '3'),
    ]);

    expect(merged, hasLength(3));
  });

  test('版本不同（Live vs 原版）即使标题歌手一致也不合并', () {
    final merged = mergeTrackResults(const [], [
      track(title: '晴天', artists: ['周杰伦'], pluginId: 'a', id: '1'),
      track(title: '晴天 (Live)', artists: ['周杰伦'], pluginId: 'b', id: '2'),
    ]);

    expect(merged, hasLength(2));
    expect(merged[0].trackSources, hasLength(1));
    expect(merged[1].trackSources, hasLength(1));
  });

  test('时长冲突（超过容差）不按规则合并', () {
    final merged = mergeTrackResults(const [], [
      track(
        title: '晴天',
        artists: ['周杰伦'],
        pluginId: 'a',
        id: '1',
        duration: const Duration(seconds: 269),
      ),
      track(
        title: '晴天',
        artists: ['周杰伦'],
        pluginId: 'b',
        id: '2',
        duration: const Duration(seconds: 400),
      ),
    ]);

    expect(merged, hasLength(2));
  });

  test('同一来源 identity 重复出现只保留一条来源', () {
    final merged = mergeTrackResults(const [], [
      track(
        title: '晴天',
        artists: ['周杰伦'],
        pluginId: 'a',
        id: '1',
        sourceKey: 'kw',
      ),
      track(
        title: '晴天',
        artists: ['周杰伦'],
        pluginId: 'a',
        id: '1',
        sourceKey: 'kw',
      ),
    ]);

    expect(merged, hasLength(1));
    expect(merged.single.trackSources, hasLength(1));
  });

  test('跨页再次合并：已有曲目与新页结果按标题歌手合并，不重复', () {
    final page1 = mergeTrackResults(const [], [
      track(title: '晴天', artists: ['周杰伦'], pluginId: 'a', id: 'a1'),
    ]);
    final page2 = mergeTrackResults(page1, [
      track(title: '晴天', artists: ['周杰伦'], pluginId: 'b', id: 'b1'),
      track(title: '七里香', artists: ['周杰伦'], pluginId: 'b', id: 'b2'),
    ]);

    expect(page2, hasLength(2));
    expect(page2.first.trackSources, hasLength(2));
    expect(page2.last.title, '七里香');
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/playback_store.dart';
import 'package:pomelo/features/playback/domain/play_mode.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 冷启动恢复后总时长显示 00:00 的回归。
///
/// 有些音源插件的条目本身不带时长（酷狗等），冷启动时引擎还没 open、
/// `mediaItem` 为空，唯一能用的时长来源就是上次播放时引擎解析出来的真实
/// 时长。它必须随快照一起落盘，否则恢复后进度条右侧永远是 00:00。
void main() {
  const track = Track(
    id: 'x',
    title: '心之火 (DJ版)',
    artists: ['张鑫'],
    // 关键：插件没给时长。
    trackSources: [
      TrackSource(id: 'x', pluginId: 'pm.11f09db0', sourceKey: 'kg'),
    ],
  );

  test('快照保存并恢复时长', () {
    const snap = PlaybackSnapshot(
      queue: [track],
      index: 0,
      mode: PlayMode.listLoop,
      position: Duration(seconds: 1),
      duration: Duration(minutes: 3, seconds: 20),
    );

    final restored = PlaybackSnapshot.fromJson(snap.toJson());
    expect(restored, isNotNull);
    expect(restored!.position, const Duration(seconds: 1));
    expect(
      restored.duration,
      const Duration(minutes: 3, seconds: 20),
      reason: '上次播放解析出的时长必须能恢复，否则冷启动显示 00:00',
    );
  });

  test('时长为空时不写入字段，读回来也是 null', () {
    const snap = PlaybackSnapshot(
      queue: [track],
      index: 0,
      mode: PlayMode.listLoop,
      position: Duration(seconds: 5),
    );
    final json = snap.toJson();
    expect(json.containsKey('durationMs'), isFalse);
    expect(PlaybackSnapshot.fromJson(json)!.duration, isNull);
  });

  test('旧快照（没有 durationMs）仍能读出，时长为 null', () {
    final json = <String, dynamic>{
      'schemaVersion': 2,
      'queue': [
        {
          'id': 'x',
          'title': '旧数据',
          'artists': <String>[],
          'album': '',
          'artwork': '',
          'duration': null,
          'genre': '',
          'releaseDate': '',
          'bitrate': '',
          'format': '',
          'pluginId': 'p1',
          'sourceKey': null,
          'identity': null,
          'raw': <String, Object?>{},
        },
      ],
      'index': 0,
      'mode': 'listLoop',
      'positionMs': 1000,
    };
    final restored = PlaybackSnapshot.fromJson(json);
    expect(restored, isNotNull);
    expect(restored!.position, const Duration(seconds: 1));
    expect(restored.duration, isNull, reason: '旧快照没有时长，不能凭空造一个');
  });
}

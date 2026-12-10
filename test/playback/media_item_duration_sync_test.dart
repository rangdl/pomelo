import 'package:flutter_test/flutter_test.dart';

import 'package:pomelo/features/playback/domain/media_item_duration_sync.dart';

void main() {
  group('MediaItemDurationSync.shouldApply', () {
    const engine = Duration(minutes: 4);

    bool apply({
      Duration engineDuration = engine,
      Duration? currentDuration,
      String? loadedId = 'track-1',
      String? mediaItemId = 'track-1',
    }) {
      return MediaItemDurationSync.shouldApply(
        engineDuration: engineDuration,
        currentDuration: currentDuration,
        loadedId: loadedId,
        mediaItemId: mediaItemId,
      );
    }

    test('引擎解析出时长、媒体项还没有时长时补发', () {
      // 真实场景：网络音源插件没给 duration，MediaItem.duration 为 null，
      // 系统时间轴 EndTime=0，进度条拖不动。这正是本次修复的核心。
      expect(apply(), isTrue);
    });

    test('媒体项已有不同时长时更新（插件给的时长不准）', () {
      expect(apply(currentDuration: const Duration(minutes: 3)), isTrue);
    });

    test('时长没变化时不重发，避免媒体卡片反复重建', () {
      expect(apply(currentDuration: engine), isFalse);
    });

    test('引擎时长仍为 0 时不写，否则时间轴被钉死在 0', () {
      expect(apply(engineDuration: Duration.zero), isFalse);
    });

    test('引擎里还没加载任何媒体时不写', () {
      expect(apply(loadedId: null), isFalse);
      expect(apply(loadedId: ''), isFalse);
    });

    test('换曲瞬间不把上一首的时长钉到新曲目上', () {
      // 引擎还停在上一首（loadedId = track-1），新曲目的 MediaItem 已就位。
      expect(apply(mediaItemId: 'track-2'), isFalse);
    });
  });
}

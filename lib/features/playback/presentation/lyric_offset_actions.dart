import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../../shared/settings/lyric_offset.dart';
import '../../library/presentation/library_data_providers.dart';
import '../../plugins/presentation/library_providers.dart';
import 'playback_providers.dart';

/// 「仅本曲」歌词偏移的写入口：把偏移保存到当前曲目激活歌词行的
/// `lyrics.offset_ms`，并刷新按曲偏移缓存。
///
/// 与全局偏移（settings 中的 `lyricOffsetMs`）互不覆盖：播放时取两者之和。
class TrackLyricOffsetActions {
  TrackLyricOffsetActions(this._ref);

  final Ref _ref;

  /// 保存当前曲目的按曲偏移（毫秒，夹到合法范围）。
  ///
  /// 曲目尚未入库时先走统一入库管线拿到 `tracks.id`，再把当前曲目换成
  /// 入库后的实体（带 id），保证后续偏移读取能按 id 命中。
  Future<void> set(Track item, int offsetMs) async {
    final value = LyricOffset.clamp(offsetMs);
    var trackId = item.id;
    if (trackId == null) {
      if (item.primarySource == null) {
        throw StateError('曲目没有可入库的来源，无法保存按曲偏移');
      }
      final library = await _ref.read(trackLibraryRepositoryProvider.future);
      final saved = await library.save(item);
      trackId = saved.track.id;
      if (trackId == null) {
        throw StateError('曲目入库失败，无法保存按曲偏移');
      }
      final current = _ref.read(nowPlayingProvider);
      if (current != null &&
          current.id == null &&
          current.identity == item.identity) {
        _ref
            .read(nowPlayingProvider.notifier)
            .set(current.copyWith(id: trackId));
      }
    }
    await _ref.read(lyricRepositoryProvider).setActiveOffsetMs(trackId, value);
    _ref.invalidate(trackLyricOffsetProvider(trackId));
  }
}

final trackLyricOffsetActionsProvider = Provider<TrackLyricOffsetActions>(
  TrackLyricOffsetActions.new,
);

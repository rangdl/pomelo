import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import '../../plugins/presentation/library_providers.dart';
import '../data/user_state_repository.dart';
import '../domain/local_library.dart';
import 'library_data_providers.dart';
import 'local_library_providers.dart';

/// 单曲评分（未评分返回 null）。读写都以 `track_user_state.rating` 为准。
final trackRatingProvider = FutureProvider.autoDispose.family<int?, int>((
  ref,
  trackId,
) async {
  final row = await ref.watch(userStateRepositoryProvider).get(trackId);
  return row?.rating;
});

/// 全部已评分曲目的评分映射（歌单按评分排序用）。
final trackRatingsProvider = FutureProvider.autoDispose<Map<int, int>>((
  ref,
) async {
  return ref.watch(userStateRepositoryProvider).allRatings();
});

/// 评分写入口：未入库曲目先入库拿到本地 id，再走 [UserStateRepository.setRating]。
///
/// 写完刷新单曲评分、评分映射与本地库视图，列表排序随之更新。
class TrackRatingActions {
  TrackRatingActions(this._ref);

  final Ref _ref;

  Future<void> setRating(Track item, int? rating) async {
    var trackId = item.id;
    if (trackId == null) {
      final source = item.primarySource;
      if (source == null) {
        throw StateError('曲目没有可入库的来源，无法评分');
      }
      final library = await _ref.read(trackLibraryRepositoryProvider.future);
      trackId = await library.findTrackIdBySource(source);
      if (trackId == null) {
        final saved = await library.save(item);
        trackId = saved.track.id;
      }
      if (trackId == null) {
        throw StateError('曲目入库失败，无法评分');
      }
    }
    await _ref.read(userStateRepositoryProvider).setRating(trackId, rating);
    _ref.invalidate(trackRatingProvider(trackId));
    _ref.invalidate(trackRatingsProvider);
    // 评分不触发本地库列表 reset（否则列表会被打回第一页 / 顶部）：
    // 列表本身不展示评分，只有「按评分排序」时顺序才会变，这时才需要重载。
    if (_ref.read(localLibraryQueryProvider).sort == LocalTrackSort.rating) {
      _ref.read(localLibraryRevisionProvider.notifier).bump();
    }
  }
}

final trackRatingActionsProvider = Provider<TrackRatingActions>(
  TrackRatingActions.new,
);

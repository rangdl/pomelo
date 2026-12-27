import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../plugins/presentation/library_providers.dart';
import '../data/lyric_repository.dart';
import '../data/user_state_repository.dart';

/// 歌词仓库（drift `lyrics` 表：歌词版本与按曲偏移）。
final lyricRepositoryProvider = Provider<LyricRepository>((ref) {
  return LyricRepository(ref.watch(libraryDatabaseProvider));
});

/// 曲目用户状态仓库（收藏 / 评分 / 播放统计）。
final userStateRepositoryProvider = Provider<UserStateRepository>((ref) {
  return UserStateRepository(ref.watch(libraryDatabaseProvider));
});

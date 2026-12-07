/// 启动快照的注入点。
///
/// 恢复「上次播放到哪」是队列模型的输入，不是界面状态，因此定义在
/// domain 层：`play_queue.dart` 读它，`presentation/playback_providers.dart`
/// 只负责从 data 层加载并注入。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/playback_store.dart';

/// 由 main() 启动时读取磁盘后注入；未 override 时返回 null。
final playbackSnapshotInitializerProvider = Provider<PlaybackSnapshot?>(
  (ref) => null,
);

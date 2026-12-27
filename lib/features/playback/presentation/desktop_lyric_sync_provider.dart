import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/platform/desktop_lyric_window.dart';
import '../../../shared/platform/platform_capabilities.dart';
import '../../../shared/settings/desktop_lyric.dart';
import '../../../shared/settings/lyric_offset.dart';
import '../application/desktop_lyric_sync.dart';
import '../data/lrc_parser.dart';
import 'playback_providers.dart';

/// 桌面歌词桥接：在应用根组件挂载一次，把主应用的歌词/播放位置/设置
/// 同步给 Windows 独立歌词窗口。
///
/// 仅 Windows 生效（`platformCapabilitiesProvider.hasDesktopLyricWindow`）：
/// 其它平台不读宿主通道，避免无意义开销。
final desktopLyricSyncProvider = Provider<void>((ref) {
  if (!ref.read(platformCapabilitiesProvider).hasDesktopLyricWindow) return;
  final host = ref.watch(desktopLyricWindowHostProvider);
  if (!host.isSupported) return;

  final sync = DesktopLyricSync(host);
  List<LyricLine> lines = ref.read(lyricLinesProvider).value ?? const [];
  final output = ref.read(playbackOutputProvider);

  // 先把歌词与位置写入缓存（窗口未显示时只缓存不下发），再应用设置：
  // 若开启则一次 show 后直接带完整歌词与当前进度，不会先闪一帧「暂无歌词」。
  sync.setLines(lines, offsetMs: ref.read(lyricOffsetProvider));
  sync.setPosition(output.position);
  sync.applySettings(ref.read(desktopLyricSettingsProvider));

  ref.listen(lyricLinesProvider, (_, next) {
    lines = next.value ?? const [];
    sync.setLines(lines, offsetMs: ref.read(lyricOffsetProvider));
  });
  ref.listen(lyricOffsetProvider, (_, offset) {
    sync.setLines(lines, offsetMs: offset);
  });
  ref.listen(desktopLyricSettingsProvider, (_, next) {
    sync.applySettings(next);
  });

  final positionSub = output.positionStream.listen(sync.setPosition);
  ref.onDispose(positionSub.cancel);

  // 用户拖动窗口结束后原生上报逻辑坐标，写回设置供下次启动恢复。
  final boundsSub = host.boundsChanged.listen((bounds) {
    unawaited(
      ref
          .read(desktopLyricSettingsProvider.notifier)
          .savePosition(bounds.x, bounds.y),
    );
  });
  ref.onDispose(boundsSub.cancel);
});

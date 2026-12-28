import 'package:flutter/material.dart';

import '../../shared/models/track.dart';
import '../ui/duration_fmt.dart';
import '../ui/tokens.dart';
import 'cover_image.dart';
import 'focus_highlight.dart';

/// 歌曲列表行:40×40 封面 + 标题 + 歌手。点击即播放,不带 chevron。
///
/// 全应用歌曲列表(搜索/收藏/历史/榜单)的唯一行组件;
/// 设置类行用 [SettingsItem],两者不要混用。
class TrackTile extends StatelessWidget {
  const TrackTile({
    super.key,
    required this.item,
    this.trailing,
    this.onTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.isPlaying = false,
    this.sourceLabels = const <String>[],
  });

  final Track item;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// 长按（移动端菜单入口）与右键（桌面端菜单入口）。
  ///
  /// 菜单项由页面传入，[TrackTile] 自身不感知播放/收藏等业务能力。
  final VoidCallback? onLongPress;
  final GestureTapDownCallback? onSecondaryTap;

  /// 是否正在播放：标题高亮 + 封面角标，便于在一长串列表里找回当前曲。
  final bool isPlaying;

  /// 来源标记（聚合搜索结果用）：拼在副标题末尾，用主题色区分。
  final List<String> sourceLabels;

  /// 行高基准:封面边长。
  static const double coverSize = 40;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final duration = _durationText();
    final artist = item.artist;
    final subtitle = [
      if (artist.isNotEmpty) artist,
      if (duration.isNotEmpty) duration,
    ].join(' · ');
    final subtitleStyle = TextStyle(
      fontSize: AppText.rowSubtitle,
      color: scheme.onSurfaceVariant,
    );
    final subtitleWidget = sourceLabels.isEmpty
        ? Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: subtitleStyle,
          )
        : Text.rich(
            TextSpan(
              children: [
                if (subtitle.isNotEmpty) TextSpan(text: '$subtitle · '),
                TextSpan(
                  text: sourceLabels.join(' / '),
                  style: TextStyle(color: scheme.primary),
                ),
              ],
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: subtitleStyle,
          );

    final tile = ListTile(
      selected: isPlaying,
      onTap: onTap,
      onLongPress: onLongPress,
      leading: ClipRRect(
        borderRadius: AppRadius.badgeBorder,
        child: SizedBox(
          width: coverSize,
          height: coverSize,
          child: Stack(
            fit: StackFit.expand,
            children: [
              CoverImage(
                url: item.artwork,
                decodeWidth: coverSize,
                iconSize: 20,
              ),
              if (isPlaying)
                const ColoredBox(
                  color: Colors.black45,
                  child: Icon(
                    Icons.graphic_eq_rounded,
                    color: AppOverlay.onMediaHigh,
                    size: 20,
                  ),
                ),
            ],
          ),
        ),
      ),
      title: Text(
        item.title.isEmpty ? '未知' : item.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: AppText.rowTitle,
          color: isPlaying ? scheme.primary : null,
        ),
      ),
      subtitle: subtitleWidget,
      trailing: trailing,
    );
    final highlighted = AppFocusHighlight(
      borderRadius: AppRadius.badge,
      child: Semantics(value: isPlaying ? '正在播放' : null, child: tile),
    );
    if (onSecondaryTap == null) return highlighted;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapDown: onSecondaryTap,
      child: highlighted,
    );
  }

  String _durationText() {
    final duration = item.duration;
    if (duration == null || duration <= Duration.zero) return '';
    return formatDuration(duration);
  }
}

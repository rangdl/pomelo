import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/lyric_alignment.dart';
import '../data/lrc_parser.dart';
import 'playback_providers.dart';

/// 歌词滚动视图:整首歌词连续滚动,当前行始终停在中间并放大高亮。
class LyricScrollView extends ConsumerStatefulWidget {
  const LyricScrollView({
    super.key,
    required this.positionStream,
    this.scrollable = false,
  });

  final Stream<Duration> positionStream;

  /// 是否接受用户的竖向拖拽。
  ///
  /// 封面可见时歌词区只有几行、本来就不需要手动滚动，但 ListView 仍会
  /// 吞掉竖动手势，导致外层「下拉关闭播放页」失效。此时关掉滚动，
  /// 手势直接穿透给外层。点歌词区进入歌词全屏后才打开。
  final bool scrollable;

  @override
  ConsumerState<LyricScrollView> createState() => LyricScrollViewState();
}

class LyricScrollViewState extends ConsumerState<LyricScrollView> {
  /// 单行歌词高度；带翻译时改为两行高度。
  static const double _lineHeight = 34;
  static const double _translatedLineHeight = 48;

  /// 当前列表实际使用的行高（有翻译时更高）。
  double _rowHeight = _lineHeight;

  final ScrollController _controller = ScrollController();
  int _lastActive = -1;

  /// 是否已完成首次定位。
  ///
  /// 进入播放页时可能已经播到中途（如暂停后再进来）：首次定位必须直接
  /// 跳到位，不能停在开头，也不该看到一长段滚动动画。
  bool _positioned = false;

  /// 用户手动拖动歌词后暂停自动滚动的时间点(4 秒后恢复)。
  DateTime? _autoPauseUntil;

  bool get _autoPaused =>
      _autoPauseUntil != null && DateTime.now().isBefore(_autoPauseUntil!);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// 用户拖动时暂停自动回中,避免和手指抢滚动。
  bool _onScroll(ScrollNotification notification) {
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _autoPauseUntil = DateTime.now().add(const Duration(seconds: 4));
    }
    return false;
  }

  /// 让第 [active] 行停在视口中间（列表上下留白 = 半个视口）。
  void _scrollToActive(int active) {
    if (active < 0) return;
    final first = !_positioned;
    if (!first && active == _lastActive) return;
    // 首次定位无条件执行：之前在 hasClients 之前调用时被丢弃的定位要补上。
    if (!first && _autoPaused) return;
    _lastActive = active;
    // 等本次布局完成后再滚动，否则拿不到正确的滚动范围。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_controller.hasClients) {
        // 首帧还没挂上 controller：保持未定位，等下一个位置事件重试。
        if (first) _lastActive = -1;
        return;
      }
      _positioned = true;
      final target = (active * _rowHeight).clamp(
        0.0,
        _controller.position.maxScrollExtent,
      );
      if (first) {
        // 进入页面直接落位到当前行，不要从头滚一遍。
        _controller.jumpTo(target);
        return;
      }
      _controller.animateTo(
        target,
        duration: const Duration(milliseconds: 360),
        curve: Curves.easeOutCubic,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final asyncLyrics = ref.watch(lyricLinesProvider);
    return asyncLyrics.when(
      // 加载中留空即可：歌词区本来就居中对齐，突然冒出一个转圈的圆圈
      // 比什么都不显示更打断注意力，而且通常几百毫秒就过去了。
      loading: () => const SizedBox.shrink(),
      error: (e, s) => const Center(
        child: Text('歌词加载失败', style: TextStyle(color: Colors.white38)),
      ),
      data: (lines) {
        if (lines.isEmpty) {
          return const Center(
            child: Text('暂无歌词', style: TextStyle(color: Colors.white38)),
          );
        }
        final hasTranslation = lines.any(
          (l) => l.translation != null && l.translation!.isNotEmpty,
        );
        _rowHeight = hasTranslation ? _translatedLineHeight : _lineHeight;
        return StreamBuilder<Duration>(
          stream: widget.positionStream,
          builder: (context, snap) {
            final pos = snap.data ?? Duration.zero;
            final active = LrcParser.activeIndex(lines, pos);
            _scrollToActive(active);
            return LayoutBuilder(
              builder: (context, constraints) {
                final pad = math.max(
                  0.0,
                  (constraints.maxHeight - _rowHeight) / 2,
                );
                return NotificationListener<ScrollNotification>(
                  onNotification: _onScroll,
                  child: ListView.builder(
                    controller: _controller,
                    // 不可滚动时（封面可见）不接竖动手势：ListView 会把手势
                    // 让给外层，「下拉关闭播放页」才生效。点击歌词行仍然有效。
                    physics: widget.scrollable
                        ? const ClampingScrollPhysics()
                        : const NeverScrollableScrollPhysics(),
                    padding: EdgeInsets.symmetric(vertical: pad),
                    itemExtent: _rowHeight,
                    itemCount: lines.length,
                    itemBuilder: (context, i) {
                      final isActive = i == active;
                      final line = lines[i];
                      final translation = line.translation;
                      final hasTrans =
                          translation != null && translation.isNotEmpty;
                      // 对齐方式由设置决定，默认居中（与改动前一致）。
                      // 左/右对齐时不能用 Center 包住——那会让整行按内容宽度
                      // 居中，文字再按 TextAlign 对齐等于没变。改成整行铺满。
                      final align = ref.watch(lyricAlignmentProvider);
                      return Align(
                        alignment: align == LyricAlignment.left
                            ? Alignment.centerLeft
                            : align == LyricAlignment.right
                            ? Alignment.centerRight
                            : Alignment.center,
                        child: AnimatedDefaultTextStyle(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOutCubic,
                          style:
                              (Theme.of(context).textTheme.bodyMedium ??
                                      const TextStyle())
                                  .copyWith(
                                    fontSize: isActive ? 20 : 15,
                                    fontWeight: isActive
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                    color: isActive
                                        ? Colors.white
                                        : Colors.white54,
                                  ),
                          // 歌词行不再响应点击：整块歌词区统一交给外层
                          // 处理「点一下切换封面/歌词全屏」，单行 seek 会抢走
                          // 这个手势，导致点在文字上时切换不生效。
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: align == LyricAlignment.left
                                  ? CrossAxisAlignment.start
                                  : align == LyricAlignment.right
                                  ? CrossAxisAlignment.end
                                  : CrossAxisAlignment.center,
                              children: [
                                Text(
                                  line.text.isEmpty ? '♪' : line.text,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: align.textAlign,
                                ),
                                if (hasTrans)
                                  Text(
                                    translation,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: align.textAlign,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w400,
                                      color: isActive
                                          ? Colors.white70
                                          : Colors.white38,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                );
              },
            );
          },
        );
      },
    );
  }
}

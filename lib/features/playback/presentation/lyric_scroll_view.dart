import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/settings/lyric_alignment.dart';
import '../../../shared/settings/lyric_color.dart';
import '../../../shared/settings/lyric_display_intent.dart';
import '../../../shared/ui/motion.dart';
import '../../../shared/ui/tokens.dart';
import '../../../shared/widgets/context_menu.dart';
import '../../../shared/widgets/top_toast.dart';
import '../data/lrc_parser.dart';
import '../domain/lyric_wrap_plan.dart';
import 'lyric_copy.dart';
import 'lyric_sweep_line.dart';
import 'playback_providers.dart';

/// 歌词滚动视图：整首歌词连续滚动，当前行始终停在中间并放大高亮。
///
/// 支持长句自动折行：原来的 `maxLines: 1` + ellipsis 会把中文长句硬截断，
/// 用户看不到完整歌词。折行后每行高度不同，滚动定位改用
/// [LyricRowGeometry] 累加前缀高度，不再用固定 `itemExtent`。
class LyricScrollView extends ConsumerStatefulWidget {
  const LyricScrollView({
    super.key,
    required this.positionStream,
    this.playingStream,
    this.playing = false,
    this.bufferingStream,
    this.buffering = false,
    this.scrollable = false,
  });

  final Stream<Duration> positionStream;

  /// 播放/缓冲状态：逐字扫光据此决定是否用本地 Ticker 插值。
  ///
  /// 不传时按暂停处理（测试与只读展示保持原行为）。
  final Stream<bool>? playingStream;
  final bool playing;
  final Stream<bool>? bufferingStream;
  final bool buffering;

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
  /// 单个**视觉行**的高度（折行后可能一行逻辑歌词占多个视觉行）。
  static const double _lineHeight = 34;

  /// 当前行放大后的字号；非当前行用小字号。
  static const double _activeFontSize = 20;
  static const double _idleFontSize = 15;

  /// 翻译文字的字号（主歌词与翻译同用一套）。
  static const double _translationFontSize = 13;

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

  /// 上次构建用的几何信息，用于判断是否需要重算滚动。
  ///
  /// 折行结果随窗口宽度/字号变化，几何变了就得重新定位。
  LyricRowGeometry? _geometry;

  /// 折行几何缓存：位置事件约 1s 一条，同一行内几何完全不变，没必要每次
  /// 都对整首歌重新算一遍行数。按「歌词列表 + 宽度 + 当前行 + 显示模式」
  /// 判定，只有这些变了才重算。
  List<LyricLine>? _geometryLines;
  double? _geometryWidth;
  int? _geometryActive;
  bool? _geometryShowTranslation;
  bool? _geometryShowRomanization;
  LyricRowGeometry? _geometryCache;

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

  /// 让第 [active] 行停在视口中间。
  void _scrollToActive(int active, double viewportHeight) {
    final geometry = _geometry;
    if (active < 0 || geometry == null || geometry.length == 0) return;
    final first = !_positioned;
    if (!first && active == _lastActive) return;
    // 首次定位无条件执行：之前在 hasClients 之前调用时被丢弃的定位要补上。
    if (!first && _autoPaused) return;
    _lastActive = active;
    // 在 build 阶段读取系统「减少动画」设置；开启时时长归零，
    // 直接在回调里跳到目标行（零时长滚动会触发 DrivenScrollActivity 断言）。
    final duration = AppMotion.of(context, AppMotion.emphasized);
    // 等本次布局完成后再滚动，否则拿不到正确的滚动范围。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_controller.hasClients) {
        // 首帧还没挂上 controller：保持未定位，等下一个位置事件重试。
        if (first) _lastActive = -1;
        return;
      }
      _positioned = true;
      final target = geometry
          .centerOffsetFor(
            active,
            viewportHeight: viewportHeight,
            paddingTop: _paddingFor(viewportHeight),
          )
          .clamp(0.0, _controller.position.maxScrollExtent);
      if (first || duration == Duration.zero) {
        // 进入页面直接落位到当前行，不要从头滚一遍。
        _controller.jumpTo(target);
        return;
      }
      _controller.animateTo(
        target,
        duration: duration,
        curve: AppMotion.standardCurve,
      );
    });
  }

  /// 列表上下留白：半个视口减去半个单行高。
  ///
  /// 减半行高是为了让首行与末行也能滚到正中——只留半个视口的话，
  /// 首行会卡在视口中心偏下一点。
  static double _paddingFor(double viewportHeight) =>
      math.max(0.0, (viewportHeight - _lineHeight) / 2);

  /// 歌词行长按 / 右键菜单：复制这一行或复制整段。
  Future<void> _showCopyMenu({
    required int index,
    required Offset position,
    required List<LyricLine> lines,
    required bool showTranslation,
    required bool showRomanization,
  }) async {
    if (index < 0 || index >= lines.length) return;
    final lineText = lyricLineCopyText(
      lines[index],
      includeTranslation: showTranslation,
      includeRomanization: showRomanization,
    );
    final allText = lyricAllCopyText(
      lines,
      includeTranslation: showTranslation,
      includeRomanization: showRomanization,
    );
    final picked = await showAppContextMenu<_LyricCopyTarget>(
      context: context,
      position: position,
      title: '复制歌词',
      items: [
        const AppMenuItem<_LyricCopyTarget>(
          label: '复制这一行',
          icon: Icons.content_copy_rounded,
          value: _LyricCopyTarget.line,
        ),
        const AppMenuItem<_LyricCopyTarget>(
          label: '复制全部歌词',
          icon: Icons.copy_all_rounded,
          value: _LyricCopyTarget.all,
        ),
      ],
    );
    if (picked == null || !mounted) return;
    final isAll = picked == _LyricCopyTarget.all;
    await Clipboard.setData(ClipboardData(text: isAll ? allText : lineText));
    if (!mounted) return;
    TopToast.success(isAll ? '已复制全部歌词' : '已复制这一行歌词');
  }

  @override
  Widget build(BuildContext context) {
    final asyncLyrics = ref.watch(lyricLinesProvider);
    final offsetMs = ref.watch(effectiveLyricOffsetProvider);
    final align = ref.watch(lyricAlignmentProvider);
    // 歌词配色：默认跟随主题色，也可在设置里固定成某一色。
    final palette = LyricPalette.resolve(
      ref.watch(lyricColorModeProvider),
      Theme.of(context).colorScheme,
    );
    final availability = ref.watch(lyricSecondaryAvailabilityProvider);
    final mode = ref
        .watch(lyricDisplayIntentProvider)
        .resolve(
          hasTranslation: availability.hasTranslation,
          hasRomanization: availability.hasRomanization,
        );
    final showTranslation =
        mode == LyricDisplayMode.translation || mode == LyricDisplayMode.both;
    final showRomanization =
        mode == LyricDisplayMode.romanization || mode == LyricDisplayMode.both;
    return asyncLyrics.when(
      // 加载中留空即可：歌词区本来就居中对齐，突然冒出一个转圈的圆圈
      // 比什么都不显示更打断注意力，而且通常几百毫秒就过去了。
      loading: () => const SizedBox.shrink(),
      error: (e, s) => const Center(
        child: Text(
          '歌词加载失败',
          style: TextStyle(color: AppOverlay.onMediaDisabled),
        ),
      ),
      data: (lines) {
        if (lines.isEmpty) {
          return const Center(
            child: Text(
              '暂无歌词',
              style: TextStyle(color: AppOverlay.onMediaDisabled),
            ),
          );
        }
        return StreamBuilder<bool>(
          stream: widget.playingStream,
          initialData: widget.playing,
          builder: (context, playingSnap) {
            return StreamBuilder<bool>(
              stream: widget.bufferingStream,
              initialData: widget.buffering,
              builder: (context, bufferingSnap) {
                final advancing =
                    (playingSnap.data ?? false) &&
                    !(bufferingSnap.data ?? false);
                return StreamBuilder<Duration>(
                  stream: widget.positionStream,
                  builder: (context, snap) {
                    final pos = snap.data ?? Duration.zero;
                    final active = LrcParser.activeIndex(
                      lines,
                      pos,
                      offset: Duration(milliseconds: offsetMs),
                    );
                    return LayoutBuilder(
                      builder: (context, constraints) {
                        final viewportHeight = constraints.maxHeight;
                        final geometry = _geometryFor(
                          lines,
                          constraints.maxWidth,
                          active,
                          showTranslation: showTranslation,
                          showRomanization: showRomanization,
                        );
                        _geometry = geometry;
                        _scrollToActive(active, viewportHeight);
                        final pad = _paddingFor(viewportHeight);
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
                            itemCount: lines.length,
                            // 折行后每行高度不同，必须用 builder 给出各自高度；
                            // 固定 itemExtent 会让长句被压扁或撑破。
                            itemExtentBuilder: (index, _) =>
                                geometry.heightAt(index),
                            itemBuilder: (context, i) {
                              return _LyricRow(
                                line: lines[i],
                                active: i == active,
                                palette: palette,
                                // 逐字高亮只在当前行做：其它行的字级进度没有意义，
                                // 而且每帧重建整屏的 Text.rich 会拖慢滚动。
                                position: i == active
                                    ? pos - Duration(milliseconds: offsetMs)
                                    : null,
                                playing: advancing,
                                align: align,
                                geometry: geometry,
                                index: i,
                                showTranslation: showTranslation,
                                showRomanization: showRomanization,
                                onShowMenu: (position) => _showCopyMenu(
                                  index: i,
                                  position: position,
                                  lines: lines,
                                  showTranslation: showTranslation,
                                  showRomanization: showRomanization,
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
          },
        );
      },
    );
  }

  LyricRowGeometry _geometryFor(
    List<LyricLine> lines,
    double maxWidth,
    int active, {
    required bool showTranslation,
    required bool showRomanization,
  }) {
    final cached = _geometryCache;
    if (cached != null &&
        identical(lines, _geometryLines) &&
        maxWidth == _geometryWidth &&
        active == _geometryActive &&
        showTranslation == _geometryShowTranslation &&
        showRomanization == _geometryShowRomanization) {
      return cached;
    }
    final geometry = _buildGeometry(
      lines,
      maxWidth,
      active,
      showTranslation: showTranslation,
      showRomanization: showRomanization,
    );
    _geometryLines = lines;
    _geometryWidth = maxWidth;
    _geometryActive = active;
    _geometryShowTranslation = showTranslation;
    _geometryShowRomanization = showRomanization;
    _geometryCache = geometry;
    return geometry;
  }

  /// 按当前可用宽度与**每行实际字号**算出折行数与几何。
  ///
  /// 关键：预算必须跟着该行真实渲染的字号走。若全部按当前行的 20sp 预算，
  /// 非当前行（15sp）的实际内容只有预算的 ~3/4，列表里会出现大片空白——
  /// 实测一句 2 视觉行的长句，20sp 预算给 3 行共 102px，15sp 实际只占 40px。
  ///
  /// 代价是当前行变化时两行高度会互换（20sp 那行变高、15sp 那行变矮）。
  /// 这是可接受的：同一时刻本来就有 `AnimatedDefaultTextStyle` 在改字号，
  /// 高度必然在动；每次 active 变化都会重新定位，位移会被动画吸收。
  LyricRowGeometry _buildGeometry(
    List<LyricLine> lines,
    double maxWidth,
    int active, {
    required bool showTranslation,
    required bool showRomanization,
  }) {
    return LyricRowGeometry(
      rowCounts: [
        for (var i = 0; i < lines.length; i++)
          _rowCountOf(
            lines[i],
            maxWidth,
            active: i == active,
            showTranslation: showTranslation,
            showRomanization: showRomanization,
          ),
      ],
      lineHeight: _lineHeight,
    );
  }

  /// 一行歌词占几个视觉行（原文 + 实际要显示的副标题）。
  ///
  /// [maxWidth] 是这一行可用的物理宽度，按该行字号换算成「半角单位数」：
  /// 中文一个字约等于字号宽度，所以单位数 ≈ `maxWidth / (字号 / 2)`。
  ///
  /// **副标题的行数必须与渲染层完全一致**：显示模式是「原词」时不能把翻译
  /// 算进预算，否则列表里每行都会多出一块空白。
  int _rowCountOf(
    LyricLine line,
    double maxWidth, {
    required bool active,
    required bool showTranslation,
    required bool showRomanization,
  }) {
    final textSize = active ? _activeFontSize : _idleFontSize;
    final textUnits = maxWidth <= 0
        ? LyricWrapPlan.maxUnitsPerRow
        : math.max(4, (maxWidth / (textSize / 2)).floor());
    final text = line.text.isEmpty ? '♪' : line.text;
    var rows = LyricWrapPlan.rowCount(text, maxUnits: textUnits);

    final secondaryUnits = maxWidth <= 0
        ? LyricWrapPlan.maxUnitsPerRow
        : math.max(4, (maxWidth / (_translationFontSize / 2)).floor());

    final trans = line.translation;
    if (showTranslation && trans != null && trans.isNotEmpty) {
      rows += LyricWrapPlan.rowCount(trans, maxUnits: secondaryUnits);
    }
    final roma = line.romanization;
    if (showRomanization && roma != null && roma.isNotEmpty) {
      rows += LyricWrapPlan.rowCount(roma, maxUnits: secondaryUnits);
    }
    return rows;
  }
}

/// 长按歌词菜单的两个复制目标。
enum _LyricCopyTarget { line, all }

/// 单行歌词（可能折成多个视觉行）。
class _LyricRow extends StatelessWidget {
  const _LyricRow({
    required this.line,
    required this.active,
    required this.palette,
    required this.align,
    required this.geometry,
    required this.index,
    required this.showTranslation,
    required this.showRomanization,
    required this.playing,
    required this.onShowMenu,
    this.position,
  });

  final LyricLine line;
  final bool active;

  /// 当前歌词颜色设置算出的各层级色值。
  final LyricPalette palette;
  final LyricAlignment align;
  final LyricRowGeometry geometry;
  final int index;

  /// 是否正在推进播放（传给逐字扫光行做本地时钟插值）。
  final bool playing;

  /// 是否显示翻译 / 音译。由显示模式决定，且必须与几何预算一致。
  final bool showTranslation;
  final bool showRomanization;

  /// 已扣除用户偏移的播放位置；非当前行为 null。
  ///
  /// 逐字高亮需要它判断「唱到哪个字了」。为 null 时不启用逐字着色——
  /// 非当前行整行都是暗的，逐字进度没有意义。
  final Duration? position;

  /// 长按（移动端）或右键（桌面端）弹出复制菜单；位置是全局坐标。
  final ValueChanged<Offset> onShowMenu;

  @override
  Widget build(BuildContext context) {
    final translation = line.translation;
    final romanization = line.romanization;
    // 只有「模式允许」且「这一行确实有」时才渲染，否则几何会多算一行。
    final trans =
        showTranslation && translation != null && translation.isNotEmpty
        ? translation
        : null;
    final roma =
        showRomanization && romanization != null && romanization.isNotEmpty
        ? romanization
        : null;
    final alignment = align == LyricAlignment.left
        ? Alignment.centerLeft
        : align == LyricAlignment.right
        ? Alignment.centerRight
        : Alignment.center;
    final crossAxis = align == LyricAlignment.left
        ? CrossAxisAlignment.start
        : align == LyricAlignment.right
        ? CrossAxisAlignment.end
        : CrossAxisAlignment.center;

    final style = (Theme.of(context).textTheme.bodyMedium ?? const TextStyle())
        .copyWith(
          fontSize: active
              ? LyricScrollViewState._activeFontSize
              : LyricScrollViewState._idleFontSize,
          fontWeight: active ? FontWeight.w700 : FontWeight.w400,
          color: active ? palette.active : palette.idle,
          height: 1.3,
        );

    // 与 _LyricScrollViewState 里算行数时保持一致：原文用当前行字号对应的
    // 单位数，副标题用小字号放宽后的单位数。这里不重算宽度，直接用几何里
    // 记录的行高来分配空间，保证「预算」与「实际」不会错位。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPressStart: (details) => onShowMenu(details.globalPosition),
      onSecondaryTapDown: (details) => onShowMenu(details.globalPosition),
      child: SizedBox(
        height: geometry.heightAt(index),
        child: Align(
          alignment: alignment,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: crossAxis,
            children: [
              AnimatedDefaultTextStyle(
                duration: AppMotion.of(context, AppMotion.quick),
                curve: AppMotion.standardCurve,
                style: style,
                child: _LyricText(
                  line: line,
                  style: style,
                  palette: palette,
                  active: active,
                  position: position,
                  playing: playing,
                  textAlign: align.textAlign,
                ),
              ),
              if (trans != null)
                _secondary(trans, active, align, romanized: false),
              if (roma != null)
                _secondary(roma, active, align, romanized: true),
            ],
          ),
        ),
      ),
    );
  }

  /// 副标题（翻译或音译）的统一样式。
  ///
  /// 音译比翻译更暗一档：日语歌同时开两者时，音译是辅助信息，不该和中文
  /// 翻译抢注意力。
  Widget _secondary(
    String text,
    bool active,
    LyricAlignment align, {
    required bool romanized,
  }) {
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text(
        text,
        softWrap: true,
        textAlign: align.textAlign,
        style: TextStyle(
          // 译文/音译 13：歌词例外（登记于 UI_DESIGN.md §3）。
          fontSize: AppText.cardTitle,
          fontWeight: FontWeight.w400,
          height: 1.3,
          color: romanized
              ? (active ? palette.idle : palette.muted)
              : (active ? palette.translation : palette.muted),
        ),
      ),
    );
  }
}

/// 歌词正文：有逐字时间轴时按扫光渲染，否则整行纯文本。
///
/// 逐字走 [LyricSweepLine]（`CustomPaint`）而不是 `Text.rich` 逐字着色：
/// 逐字着色只能「到点变色」，一个字啪一下亮起来，没有过渡。扫光按字的真实
/// 宽度算出一条带羽化的光带连续扫过整行，字是渐亮的（对齐 md3Music / Apple
/// Music 的观感）。
///
/// 行级歌词仍然用普通 [Text]，保证折行预算与实际布局一致。
class _LyricText extends StatelessWidget {
  const _LyricText({
    required this.line,
    required this.style,
    required this.palette,
    required this.active,
    required this.position,
    required this.playing,
    required this.textAlign,
  });

  final LyricLine line;
  final TextStyle style;

  /// 当前歌词颜色设置算出的各层级色值。
  final LyricPalette palette;
  final bool active;
  final Duration? position;
  final bool playing;
  final TextAlign textAlign;

  @override
  Widget build(BuildContext context) {
    final text = line.text.isEmpty ? '♪' : line.text;
    final pos = position;
    // 非当前行、没有位置、或没有逐字时间轴：整行纯文本，不参与逐字着色。
    if (!active || pos == null || !line.hasWordTiming) {
      return Text(
        text,
        // 折行交给 Text 自己按可用宽度处理；几何只负责给足高度。
        softWrap: true,
        textAlign: textAlign,
      );
    }

    return LyricSweepLine(
      line: line,
      position: pos,
      style: style,
      textAlign: textAlign,
      // 已唱 = 当前行主色；未唱必须显式指定，不能靠继承外层样式——
      // 外层给当前行的就是主色，与已唱一模一样，逐字高亮会在视觉上完全
      // 看不出来（表现为「有逐字数据却像整行一起亮」）。
      sungColor: palette.active,
      unsungColor: palette.idle,
      playing: playing,
    );
  }
}

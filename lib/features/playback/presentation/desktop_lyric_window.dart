import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../shared/ui/tokens.dart';
import '../data/desktop_lyric_payload.dart';
import '../data/lrc_parser.dart';
import 'lyric_sweep_line.dart';

/// 桌面歌词独立窗口的入口（第二个 Flutter 引擎）。
///
/// 同一份 bundle 里由原生 runner 以 `--desktop-lyric` 参数启动；不初始化
/// 数据库、音频引擎、插件与 Riverpod，只监听原生转发的歌词载荷与播放位置，
/// 复用主应用同一套 [LyricSweepLine] 逐字扫光渲染。
void runDesktopLyricWindow() {
  runApp(const DesktopLyricWindowApp());
}

/// 独立歌词窗口的根组件。
///
/// 与原生通信走 `pomelo/desktop_lyric_view`：
/// - 原生 → Dart：`setLyric`（JSON 字符串）、`setPosition`（毫秒）；
/// - Dart → 原生：`ready`（处理器就绪，原生随后补发缓存状态）。
class DesktopLyricWindowApp extends StatefulWidget {
  const DesktopLyricWindowApp({super.key, this.channel});

  /// 单测可注入 mock channel；正式运行走默认通道名。
  final MethodChannel? channel;

  @override
  State<DesktopLyricWindowApp> createState() => _DesktopLyricWindowAppState();
}

class _DesktopLyricWindowAppState extends State<DesktopLyricWindowApp> {
  late final MethodChannel _channel =
      widget.channel ?? const MethodChannel('pomelo/desktop_lyric_view');

  DesktopLyricPayload? _payload;
  Duration _position = Duration.zero;

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler(_handleCall);
    // 通知原生可以下发缓存状态；失败不影响后续推送。
    _channel.invokeMethod<void>('ready').catchError((Object _) {});
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  Future<Object?> _handleCall(MethodCall call) async {
    switch (call.method) {
      case 'setLyric':
        final raw = call.arguments is String
            ? call.arguments as String
            : (call.arguments is Map
                  ? (call.arguments as Map)['payload']
                  : null);
        final payload = raw is String
            ? DesktopLyricPayload.tryDecode(raw)
            : null;
        if (mounted) {
          setState(() => _payload = payload);
        }
      case 'setPosition':
        final args = call.arguments;
        final ms = args is int ? args : (args is num ? args.toInt() : null);
        if (ms == null) return null;
        if (mounted) {
          setState(() => _position = Duration(milliseconds: ms));
        }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '桌面歌词',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: AppDesktopLyricWindow.background,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xl,
              vertical: AppSpacing.sm,
            ),
            child: DesktopLyricWindowView(
              payload: _payload,
              position: _position,
            ),
          ),
        ),
      ),
    );
  }
}

/// 桌面歌词内容：仅渲染当前行，逐字行复用 [LyricSweepLine]。
///
/// 与主播放页的滚动列表不同，桌面窗口只显示「当前这一句」（常见桌面歌词
/// 形态），所以直接按 [LrcParser.activeIndex] 取行；长句由 TextPainter
/// 在窗口宽度内自动折行。
class DesktopLyricWindowView extends StatelessWidget {
  const DesktopLyricWindowView({
    super.key,
    required this.payload,
    required this.position,
  });

  final DesktopLyricPayload? payload;
  final Duration position;

  @override
  Widget build(BuildContext context) {
    final payload = this.payload;
    if (payload == null || payload.lines.isEmpty) {
      return Text(
        AppDesktopLyricWindow.emptyText,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: payload?.fontSize ?? AppDesktopLyricWindow.defaultFontSize,
          color: AppOverlay.onMediaDisabled,
          fontWeight: FontWeight.w500,
        ),
      );
    }

    final offset = Duration(milliseconds: payload.offsetMs);
    final active = LrcParser.activeIndex(
      payload.lines,
      position,
      offset: offset,
    );
    final index = active < 0
        ? 0
        : (active >= payload.lines.length ? payload.lines.length - 1 : active);
    final line = payload.lines[index];
    // 扫光位置与主播放页一致：先扣除用户偏移，再按字的时间轴推进。
    final sweepPosition = position - offset;
    final style = TextStyle(
      fontSize: payload.fontSize,
      fontWeight: FontWeight.w600,
      height: AppDesktopLyricWindow.lineHeight,
      color: payload.textColor,
    );
    final unsungColor = payload.textColor.withValues(
      alpha: AppDesktopLyricWindow.unsungAlpha,
    );

    final strokeStyle = style.copyWith(
      color: null,
      foreground: Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = payload.strokeWidth
        ..strokeJoin = StrokeJoin.round
        ..color = payload.strokeColor,
    );
    final strokeText = Text(
      line.text,
      textAlign: TextAlign.center,
      style: strokeStyle,
    );

    return Stack(
      alignment: Alignment.center,
      children: [
        if (payload.strokeWidth > 0) strokeText,
        if (line.hasWordTiming)
          LyricSweepLine(
            line: line,
            position: sweepPosition,
            style: style,
            sungColor: payload.textColor,
            unsungColor: unsungColor,
          )
        else
          Text(line.text, textAlign: TextAlign.center, style: style),
      ],
    );
  }
}

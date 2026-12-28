import 'dart:async';

import '../../../shared/platform/desktop_lyric_window.dart';
import '../../../shared/settings/desktop_lyric.dart';
import '../data/desktop_lyric_payload.dart';
import '../data/lrc_parser.dart';

/// 桌面歌词同步逻辑：把「歌词行 / 播放位置 / 设置」翻译成宿主窗口调用。
///
/// 与 Riverpod 解耦，方便单测：
/// - 设置只改位置（拖动保存）时不重发歌词与窗口指令；
/// - 歌词行或样式没变时不重发整首载荷（比较编码后的 JSON）；
/// - 播放位置按毫秒去重，只在启用窗口后下发；
/// - 关闭窗口后清掉缓存，下次开启会重新下发完整状态。
class DesktopLyricSync {
  DesktopLyricSync(this._host);

  final DesktopLyricWindowHost _host;

  DesktopLyricSettings _settings = const DesktopLyricSettings();
  List<LyricLine> _lines = const [];
  int _offsetMs = 0;
  bool _shown = false;
  String? _lastPayloadJson;
  Duration _currentPosition = Duration.zero;
  Duration? _lastSentPosition;
  bool _optionsSent = false;
  bool _sentLocked = false;
  bool _sentClickThrough = false;

  bool get isShown => _shown;

  /// 应用设置：按需显示/隐藏、更新交互开关；样式变化会触发重发歌词。
  void applySettings(DesktopLyricSettings next) {
    final previous = _settings;
    _settings = next;

    if (next.enabled != _shown) {
      if (next.enabled) {
        _shown = true;
        // 刚打开时强制重发全部状态，避免窗口复用旧缓存。
        _lastPayloadJson = null;
        _lastSentPosition = null;
        _optionsSent = false;
        unawaited(_host.show(x: next.positionX, y: next.positionY));
        _pushOptions(force: true);
        _pushPayload(force: true);
        _pushPosition(force: true);
      } else {
        _shown = false;
        _lastPayloadJson = null;
        _lastSentPosition = null;
        _optionsSent = false;
        unawaited(_host.hide());
      }
      return;
    }

    if (!next.enabled) return;

    // 位置保存（拖动结束）也会触发 applySettings：只有交互开关变了才下发。
    if (!_optionsSent ||
        previous.locked != next.locked ||
        previous.clickThrough != next.clickThrough) {
      _pushOptions(force: false);
    }
    // 样式 / 偏移 / 歌词行变化都由载荷比较兜底：没变不会真的发出去。
    _pushPayload();
  }

  /// 歌词行或偏移变化。
  void setLines(List<LyricLine> lines, {required int offsetMs}) {
    _lines = lines;
    _offsetMs = offsetMs;
    if (!_shown) return;
    _pushPayload();
  }

  /// 播放位置变化（高频路径，仅发毫秒数）。
  void setPosition(Duration position) {
    _currentPosition = position;
    if (!_shown) return;
    if (_lastSentPosition == position) return;
    _lastSentPosition = position;
    unawaited(_host.setPosition(position));
  }

  void _pushOptions({required bool force}) {
    final locked = _settings.locked;
    final clickThrough = _settings.clickThrough;
    if (!force &&
        _optionsSent &&
        locked == _sentLocked &&
        clickThrough == _sentClickThrough) {
      return;
    }
    _optionsSent = true;
    _sentLocked = locked;
    _sentClickThrough = clickThrough;
    unawaited(_host.setOptions(locked: locked, clickThrough: clickThrough));
  }

  void _pushPayload({bool force = false}) {
    if (!_shown) return;
    final payload = DesktopLyricPayload(
      lines: _lines,
      offsetMs: _offsetMs,
      fontSize: _settings.fontSize.size,
      textColor: _settings.textColor.color,
      strokeColor: _settings.strokeColor.color,
      strokeWidth: kDesktopLyricStrokeWidth,
    );
    final encoded = payload.encode();
    if (!force && encoded == _lastPayloadJson) return;
    _lastPayloadJson = encoded;
    unawaited(_host.setLyric(encoded));
  }

  void _pushPosition({bool force = false}) {
    if (!_shown) return;
    final position = _currentPosition;
    if (!force && _lastSentPosition == position) return;
    _lastSentPosition = position;
    unawaited(_host.setPosition(position));
  }
}

/// 桌面歌词描边宽度（逻辑像素）。
const double kDesktopLyricStrokeWidth = 3;

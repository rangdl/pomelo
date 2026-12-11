/// 均衡器的纯数据模型：频段、增益、预设，以及「增益 → mpv af 字符串」的转换。
///
/// 这一层不依赖 Flutter、不依赖播放器，全部可以单测。
library;

/// 10 段中心频率（Hz），按倍频程排布。
///
/// 与主流播放器（foobar2000、Poweramp 等）的 10 段标准一致：
/// 每段中心频率是上一段的两倍，带宽 1 个倍频程时相邻段刚好衔接。
const List<int> kEqualizerFrequencies = <int>[
  31,
  62,
  125,
  250,
  500,
  1000,
  2000,
  4000,
  8000,
  16000,
];

/// 频段数量。所有增益列表长度都必须等于它。
const int kEqualizerBandCount = 10;

/// 单段增益上下限（dB）。
///
/// 取 ±15 是用户要求的口径（部分播放器如 Poweramp 也用这一档）。相比
/// ±12 给了更大的调整余量，代价是满增益叠加更容易削波——界面上的削波
/// 提示因此更重要，不要去掉。
const double kEqualizerGainLimit = 15.0;

/// 平坦（全 0）增益。
const List<double> kEqualizerFlatGains = <double>[0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

/// 内置预设。
///
/// 增益值是按常见调音经验给的初始值，属于听感参数，最终应在真机上按耳机
/// 校准——这里只保证「量级合理、不削波、有明确音色倾向」。
enum EqualizerPreset {
  flat('平坦', kEqualizerFlatGains),

  pop('流行', [1.5, 2.5, 2, 0, -1, -0.5, 1.5, 2.5, 2, 1.5]),

  rock('摇滚', [3, 2.5, 1, -1, -1.5, 0, 1.5, 2.5, 3, 3]),

  jazz('爵士', [2.5, 2, 1.5, 1.5, -1, -1, 0, 1, 2, 2.5]),

  classical('古典', [2.5, 2, 1, 0.5, 0, 0, 0.5, 1, 1.5, 2]),

  bassBoost('低音增强', [6, 5, 3.5, 1.5, 0, 0, 0, 0, 0, 0]),

  vocal('人声', [-1.5, -1, 0, 1.5, 3, 3.5, 3, 1.5, 0, -1]),

  electronic('电子', [4.5, 4, 1.5, 0, -1.5, 0.5, 1.5, 2.5, 3, 3.5]);

  const EqualizerPreset(this.label, this.gains);

  /// 设置页显示的名字。
  final String label;

  /// 该预设的 10 段增益（dB）。
  final List<double> gains;

  /// 按持久化的 key 查找；未知 key 返回 null（调用方决定如何降级）。
  static EqualizerPreset? fromKey(String? key) {
    if (key == null || key.isEmpty) return null;
    for (final p in EqualizerPreset.values) {
      if (p.name == key) return p;
    }
    return null;
  }

  /// 与给定增益完全匹配的预设；不匹配时返回 null（表示「自定义」）。
  ///
  /// 只在设置页展示用，容差取 0.05 dB：滑杆步进是 0.5 dB，
  /// 手拖回预设值时应能正确识别。
  static EqualizerPreset? match(List<double> gains) {
    for (final p in EqualizerPreset.values) {
      if (_sameGains(p.gains, gains)) return p;
    }
    return null;
  }

  static bool _sameGains(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i] - b[i]).abs() > 0.05) return false;
    }
    return true;
  }
}

/// 把增益规整到合法长度与范围内。
///
/// 长度不足补 0、超长截断、非有限值（NaN/Infinity）归零。用于读取持久化
/// 数据和被动接收外部输入时兜底，任何情况都不抛异常。
List<double> normalizeGains(List<dynamic>? raw) {
  final out = List<double>.filled(kEqualizerBandCount, 0);
  if (raw == null) return out;
  for (var i = 0; i < kEqualizerBandCount && i < raw.length; i++) {
    final v = raw[i];
    if (v is! num || !v.isFinite) continue;
    out[i] = v.toDouble().clamp(-kEqualizerGainLimit, kEqualizerGainLimit);
  }
  return out;
}

/// 是否应视为「平坦」（无需生成滤波链）。
bool isFlat(List<double> gains) => gains.every((g) => g.abs() < _kSilentGain);

/// 低于这个增益就当作 0：ffmpeg equalizer 的 g=0 对听感无影响，
/// 但每多一段就多一份 DSP 开销。
const double _kSilentGain = 0.05;

/// 响度归一的 `dynaudnorm` 参数。
///
/// 用 mpv/ffmpeg 内置的动态归一，而不是按 LUFS 静态算增益：Pomelo 拿不到
/// 曲目响度（`Track` 没有该字段，自有插件与 LX 脚本都不返回，音源接口普遍
/// 也不提供）。要做静态归一就得自己解码整首歌测 LUFS，那是另一个量级的工作。
///
/// - `f=500`：分析窗口 500ms。默认 150ms 太短，语音/鼓点会被逐句抽动。
/// - `g=15`：最大增益 15dB。再高会把底噪一起抬起来。
/// - `p=0.9`：峰值目标 0.9（约 -1dB），给重采样留余量，避免削波。
/// - `m=10`：最大放大倍数，与 g 互为上限，取更严的那个。
/// - `s=0`：不做逐帧平滑（0 = 关闭），保留瞬态；平滑会让打击乐发闷。
const String kLoudnessNormFilter = 'dynaudnorm=f=500:g=15:p=0.9:m=10:s=0';

/// 生成 mpv 的 `af`（audio filter）属性值。
///
/// [gains] 是均衡器各频段增益；[normalizeLoudness] 表示是否叠加响度归一。
///
/// **均衡器与响度归一必须一起拼**：`af` 是单个字符串属性，谁后写谁生效。
/// 两边各自 `setProperty('af', ...)` 会让用户「开着均衡器打开响度归一，
/// 均衡器就没了」。所有滤镜链都从这一个函数产出，从根上避免互相覆盖。
///
/// **必须走 lavfi 桥接**：`equalizer` 与 `dynaudnorm` 都是 ffmpeg 滤镜，
/// 不是 mpv 原生滤镜。直接写 `af=equalizer=...` 会报
/// `Filter 'equalizer' not found.`，必须写成 `af=lavfi=[...]`。
///
/// 顺序：均衡器在前、响度在后。`dynaudnorm` 按输入电平调增益，放在均衡器
/// 之后意味着它补偿的是「均衡后」的电平，与用户实际听到的一致。
///
/// 返回空串表示清除滤镜链。
///
/// 注意：这里刻意**不附加 scaletempo**。当前 `PlayerConfiguration.pitch`
/// 为 false，media_kit 变速走 `speed` 属性、不碰 `af`；一旦将来开启 pitch，
/// `setRate()` 会把整个 `af` 覆盖成 `scaletempo:...`（见 media_kit
/// `real.dart` 的 setRate 实现），均衡器会被静默冲掉——届时必须改为
/// 这里自己拼上 `scaletempo`，并在变速后重新下发。
String buildAudioFilter(List<double> gains, {bool normalizeLoudness = false}) {
  final normalized = normalizeGains(gains);
  final parts = <String>[];
  if (!isFlat(normalized)) {
    for (var i = 0; i < normalized.length; i++) {
      final g = normalized[i];
      if (g.abs() < _kSilentGain) continue;
      // t=q + w=1：Q 带宽 1 个倍频程，与频段间距匹配，相邻段不会过度叠加。
      // 用 toStringAsFixed(1)：直接插值可能产生 1e-7 这类科学计数法，
      // mpv 的滤镜参数解析器不接受。
      parts.add(
        'equalizer=f=${kEqualizerFrequencies[i]}:t=q:w=1:g=${g.toStringAsFixed(1)}',
      );
    }
  }
  if (normalizeLoudness) parts.add(kLoudnessNormFilter);
  return parts.isEmpty ? '' : 'lavfi=[${parts.join(',')}]';
}

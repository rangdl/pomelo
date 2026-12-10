import '../../../shared/models/track_source.dart';

/// 音质逐档降级的纯逻辑。
///
/// 为什么需要它：上游在请求音质不可用时常**静默返回更低音质**
/// （拿 320k 的地址冒充 flac），有时直接报错。「拿到链接」不等于
/// 「拿到请求的音质」（md3Music 的 `kugou_api_client.dart` 有同样结论）。
///
/// 这里只回答两个问题：
/// 1. 这一档应该用插件能懂的哪种写法去请求（[valueFor]）；
/// 2. 插件回填的实际音质，算不算达标（[verdict]）。
///
/// 不依赖 Flutter，也不碰网络——方便单测。
class QualityDowngradePlan {
  QualityDowngradePlan(this.requestedKey)
    : tiers = qualityFallbackOrder(requestedKey);

  /// 用户请求的统一档位名（`flac24bit` / `flac` / `320k` / `128k`）。
  final String requestedKey;

  /// 从请求档位往下的降级顺序，含请求档本身。
  final List<String> tiers;

  /// 把统一档位名转成该插件格式的写法。
  ///
  /// PM 用 `128k/320k/flac/flac24bit`；MusicFree / LX 用
  /// `low/standard/high/super`。降级到哪一档就传对应档位的写法，
  /// 否则插件收到一个它不认识的名字会直接报错。
  String valueFor(String tierKey, {required bool isPm}) {
    if (isPm) return tierKey;
    return switch (tierKey) {
      kQuality128k => 'low',
      kQuality320k => 'standard',
      kQualityFlac => 'high',
      kQualityFlac24bit => 'super',
      _ => tierKey,
    };
  }

  /// 判定插件回填的实际音质。
  ///
  /// [actualQuality] 是插件返回的原始档位名（可能是 `super` 这种插件写法，
  /// 也可能是 `flac` 这种统一写法）；为空表示插件没声明。
  ///
  /// [currentIndex] 是本次请求在 [tiers] 里的下标。
  QualityVerdict verdict(String? actualQuality, int currentIndex) {
    final actualKey = qualityKeyOf(actualQuality);
    // 插件没声明实际音质：无从校验。接受——否则会平白多请求三次。
    if (actualKey == null) return QualityVerdict.accept;
    final actualIndex = tiers.indexOf(actualKey);
    // 插件给了不在降级链里的档位（例如统一档位表里没有的）：
    // 无从比较，接受，避免无限降级。
    if (actualIndex < 0) return QualityVerdict.accept;
    // 正好是这一档，或比这一档还高（插件给了更好的）——接受。
    if (actualIndex <= currentIndex) return QualityVerdict.accept;
    // 上游静默给了更低档：记下来当兜底，继续往下降。
    return QualityVerdict.keepDowngrading;
  }

  /// 是否还有下一档可试。
  bool hasNext(int currentIndex) => currentIndex + 1 < tiers.length;

  /// 下一档的统一档位名；没有时返回 null。
  String? next(int currentIndex) =>
      hasNext(currentIndex) ? tiers[currentIndex + 1] : null;
}

/// [QualityDowngradePlan.verdict] 的结果。
enum QualityVerdict {
  /// 拿到的音质达标（或无法判断），可以直接用。
  accept,

  /// 拿到的比请求的低：先记下作为兜底，继续往下降。
  keepDowngrading,
}

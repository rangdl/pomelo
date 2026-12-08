/// 曲目的一条播放来源，以及该来源下的音质档位。
///
/// 宿主把「一首歌」和「从哪播」分开：`Track` 是本地媒体库实体，
/// `TrackSource` 是它的一条可播放来源。同一首歌从酷狗和 QQ 音乐各进来一次，
/// 就是一条 `Track` 挂两条 `TrackSource`。
///
/// 分层约束：`raw` 是插件原始条目，**只能在 `compat/` 里读写**（架构硬规则 3）。
/// 其它代码需要通过 `compat/track_adapter.dart` 的 payload 函数还原它。
library;

/// 音源 key 的命名空间。
///
/// 只有 PM 插件有真实的值；MusicFree / LX 的条目不带 `sourceKey`，
/// identity 走「插件私有」分支。
enum SourceIdSpace {
  /// 公共命名空间：同一 sourceKey 在不同插件间视为同一份曲目 id。
  shared,

  /// 插件私有：sourceKey 只在本插件内有意义。
  private,
}

/// 一个音质档位的描述。
///
/// 档位统一为 `128k / 320k / flac / flac24bit`；MusicFree 的
/// `low/standard/high/super` 在兼容层转换（见 `qualityKeyOf`）。
class TrackVariant {
  const TrackVariant({
    required this.qualityKey,
    this.bitrate,
    this.sampleRate,
    this.bitDepth,
    this.format,
    this.available = true,
  });

  /// 统一档位名：[kQuality128k] / [kQuality320k] / [kQualityFlac] / [kQualityFlac24bit]。
  final String qualityKey;

  /// 码率（kbps）；无损档位通常为空。
  final int? bitrate;

  /// 采样率（Hz）；仅无损档位有值。
  final int? sampleRate;

  /// 位深；仅无损档位有值。
  final int? bitDepth;

  /// 容器/编码，如 `mp3` / `flac` / `m4a` / `opus`。
  final String? format;

  /// 该档位此刻是否可用。
  final bool available;

  bool get isLossless =>
      qualityKey == kQualityFlac || qualityKey == kQualityFlac24bit;

  TrackVariant copyWith({bool? available}) => TrackVariant(
    qualityKey: qualityKey,
    bitrate: bitrate,
    sampleRate: sampleRate,
    bitDepth: bitDepth,
    format: format,
    available: available ?? this.available,
  );

  Map<String, dynamic> toJson() => {
    'qualityKey': qualityKey,
    if (bitrate != null) 'bitrate': bitrate,
    if (sampleRate != null) 'sampleRate': sampleRate,
    if (bitDepth != null) 'bitDepth': bitDepth,
    if (format != null) 'format': format,
    'available': available,
  };

  static TrackVariant? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final key = _textOf(raw['qualityKey']);
    if (key.isEmpty) return null;
    return TrackVariant(
      qualityKey: key,
      bitrate: _intOf(raw['bitrate']),
      sampleRate: _intOf(raw['sampleRate']),
      bitDepth: _intOf(raw['bitDepth']),
      format: _textOf(raw['format']).isEmpty ? null : _textOf(raw['format']),
      available: raw['available'] != false,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is TrackVariant &&
      other.qualityKey == qualityKey &&
      other.bitrate == bitrate &&
      other.sampleRate == sampleRate &&
      other.bitDepth == bitDepth &&
      other.format == format &&
      other.available == available;

  @override
  int get hashCode =>
      Object.hash(qualityKey, bitrate, sampleRate, bitDepth, format, available);

  @override
  String toString() =>
      'TrackVariant($qualityKey${format == null ? '' : ', $format'})';
}

/// 统一的音质档位名。
const String kQuality128k = '128k';
const String kQuality320k = '320k';
const String kQualityFlac = 'flac';
const String kQualityFlac24bit = 'flac24bit';

/// 全部统一档位，按音质从低到高。
const List<String> kQualityKeys = <String>[
  kQuality128k,
  kQuality320k,
  kQualityFlac,
  kQualityFlac24bit,
];

/// 把插件返回的档位名归一成统一档位。
///
/// MusicFree 用 `low/standard/high/super`，PM / LX 用
/// `128k/320k/flac/flac24bit`，还有插件返回 `128/320` 这类裸数字。
/// 无法识别时返回 null（调用方决定是跳过还是按默认档位处理）。
String? qualityKeyOf(String? raw) {
  final value = (raw ?? '').trim().toLowerCase();
  if (value.isEmpty) return null;
  return switch (value) {
    'low' || '128' || '128k' => kQuality128k,
    'standard' || '320' || '320k' => kQuality320k,
    'high' || 'flac' || 'lossless' => kQualityFlac,
    'super' || 'flac24bit' || 'hi-res' || 'hires' => kQualityFlac24bit,
    _ => null,
  };
}

/// 用户音质偏好 → 首选档位及其降级顺序。
///
/// 与 `AudioQuality` 一一对应：请求无损时允许退到低档，请求低品时不会
/// 反而去用更高档（与 MusicFree 的降级语义一致）。
List<String> qualityFallbackOrder(String preferred) => switch (preferred) {
  kQualityFlac24bit => const [
    kQualityFlac24bit,
    kQualityFlac,
    kQuality320k,
    kQuality128k,
  ],
  kQualityFlac => const [kQualityFlac, kQuality320k, kQuality128k],
  kQuality320k => const [kQuality320k, kQuality128k],
  _ => const [kQuality128k],
};

/// 一条播放来源。
class TrackSource {
  const TrackSource({
    required this.id,
    this.pluginId,
    this.sourceKey,
    this.idSpace = SourceIdSpace.private,
    this.raw = const <String, Object?>{},
    this.variants = const <TrackVariant>[],
  });

  /// 曲目在所属插件内的唯一 id。
  final String id;

  /// 来源插件 id。
  final String? pluginId;

  /// 音源标识；MusicFree / LX 为空。
  final String? sourceKey;

  /// sourceKey 的命名空间。PM 插件的 `shared` 源可跨插件命中同一首歌。
  final SourceIdSpace idSpace;

  /// 插件原始条目。
  ///
  /// **可丢弃**：反序列化失败、插件版本不匹配时可以置空，此时该来源仍可展示，
  /// 但播放需要按 `pluginId + id` 重新向插件要一次数据。
  final Map<String, Object?> raw;

  /// 该来源支持的全部音质档位。空列表表示插件不声明档位
  /// （大多数 MusicFree / LX 插件），此时按用户偏好直接调 `getMediaSource`。
  final List<TrackVariant> variants;

  /// 宿主去重键：完全由本来源自己的字段拼出，不查插件、不落盘。
  ///
  /// - PM 共享源：`kg:123` —— 多个声明 `kg@shared` 的插件视为同一首；
  /// - PM 私有源：`<pluginId>:kg:123`；
  /// - MusicFree / LX：`<pluginId>:123`。
  String get identity {
    if (id.isEmpty) return '';
    final key = sourceKey;
    final hasKey = key != null && key.isNotEmpty;
    if (hasKey && idSpace == SourceIdSpace.shared) return '$key:$id';
    final plugin = pluginId;
    if (plugin != null && plugin.isNotEmpty) {
      return hasKey ? '$plugin:$key:$id' : '$plugin:$id';
    }
    return hasKey ? '$key:$id' : id;
  }

  /// 按用户偏好挑一个可用档位；没有匹配的档位时返回 null。
  TrackVariant? pickVariant(String preferred) {
    if (variants.isEmpty) return null;
    for (final key in qualityFallbackOrder(preferred)) {
      for (final variant in variants) {
        if (variant.qualityKey == key && variant.available) return variant;
      }
    }
    return null;
  }

  TrackSource copyWith({
    String? id,
    String? pluginId,
    String? sourceKey,
    SourceIdSpace? idSpace,
    Map<String, Object?>? raw,
    List<TrackVariant>? variants,
  }) => TrackSource(
    id: id ?? this.id,
    pluginId: pluginId ?? this.pluginId,
    sourceKey: sourceKey ?? this.sourceKey,
    idSpace: idSpace ?? this.idSpace,
    raw: raw ?? this.raw,
    variants: variants ?? this.variants,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    if (pluginId != null) 'pluginId': pluginId,
    if (sourceKey != null) 'sourceKey': sourceKey,
    'idSpace': idSpace.name,
    'raw': raw,
    if (variants.isNotEmpty) 'variants': [for (final v in variants) v.toJson()],
  };

  static TrackSource? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = _textOf(raw['id']);
    if (id.isEmpty) return null;
    final pluginId = _textOf(raw['pluginId']);
    final sourceKey = _textOf(raw['sourceKey']);
    final rawPayload = raw['raw'];
    final rawVariants = raw['variants'];
    return TrackSource(
      id: id,
      pluginId: pluginId.isEmpty ? null : pluginId,
      sourceKey: sourceKey.isEmpty ? null : sourceKey,
      idSpace: raw['idSpace'] == 'shared'
          ? SourceIdSpace.shared
          : SourceIdSpace.private,
      raw: rawPayload is Map
          ? <String, Object?>{
              for (final entry in rawPayload.entries)
                '${entry.key}': entry.value,
            }
          : const <String, Object?>{},
      variants: rawVariants is List
          ? [for (final item in rawVariants) ?TrackVariant.fromJson(item)]
          : const <TrackVariant>[],
    );
  }

  @override
  String toString() => 'TrackSource($identity, variants=${variants.length})';
}

String _textOf(Object? value) {
  if (value == null) return '';
  final text = '$value'.trim();
  if (text == 'null' || text == 'undefined') return '';
  return text;
}

int? _intOf(Object? value) {
  if (value is int) return value;
  if (value is num) return value.round();
  final text = _textOf(value);
  if (text.isEmpty) return null;
  return num.tryParse(text)?.round();
}

/// 曲目的一条播放来源，以及该来源下的音质档位。
///
/// 宿主把「一首歌」和「从哪播」分开：`Track` 是本地媒体库实体，
/// `TrackSource` 是它的一条可播放来源。同一首歌从酷狗和 QQ 音乐各进来一次，
/// 就是一条 `Track` 挂两条 `TrackSource`。
///
/// 分层约束：`raw` 是插件原始条目，**只能在 `compat/` 里读写**（架构硬规则 3）。
/// 其它代码需要通过 `compat/track_adapter.dart` 的 payload 函数还原它。
library;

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

/// 来源类型（`track_sources.origin_kind`）。
///
/// 宿主只认两类来源：插件（在线音源 / 媒体服务器，统一走插件协议）
/// 与文件源（本地目录 / SMB / WebDAV 等文件协议，宿主内置）。
const String kOriginKindPlugin = 'plugin';
const String kOriginKindFile = 'file';

/// 一条播放来源。
class TrackSource {
  const TrackSource({
    required this.id,
    this.pluginId,
    this.sourceKey,
    this.raw = const <String, Object?>{},
    this.variants = const <TrackVariant>[],
    this.originKind = kOriginKindPlugin,
    this.fileSourceId,
    this.fileId,
    this.filePath,
    this.originKey = '',
    this.startMs = 0,
    this.endMs,
    this.cuePath,
    this.qualityScore = 0,
    this.priority = 0,
  });

  /// 曲目在所属插件内的唯一 id。
  final String id;

  /// 来源插件 id。
  final String? pluginId;

  /// 音源标识；MusicFree / LX 为空。
  final String? sourceKey;

  /// 插件原始条目。
  ///
  /// **可丢弃**：反序列化失败、插件版本不匹配时可以置空，此时该来源仍可展示，
  /// 但播放需要按 `pluginId + id` 重新向插件要一次数据。
  final Map<String, Object?> raw;

  /// 该来源支持的全部音质档位。空列表表示插件不声明档位
  /// （大多数 MusicFree / LX 插件），此时按用户偏好直接调 `getMediaSource`。
  final List<TrackVariant> variants;

  /// 来源类型：`plugin`（插件）或 `file`（文件源）。
  final String originKind;

  /// 文件来源的文件源 id（`file_sources.id`）。
  final int? fileSourceId;

  /// 文件来源的文件行 id（`files.id`）。
  final int? fileId;

  /// 文件来源相对根目录的路径（`files.path`）。
  ///
  /// 与 [id] 分开：本地归档/旧数据里 [id] 是文件绝对路径，而文件源扫描出来
  /// 的路径是相对 `root_path` 的。`origin_key` 统一为 `file:<path>`。
  final String? filePath;

  /// 稳定标识（`track_sources.origin_key`）：plugin → identity；file → `file:<path>`。
  ///
  /// 空串表示未从库读回，此时 [identity] 按原有规则现算。
  final String originKey;

  /// CUE 分轨起始毫秒。
  final int startMs;

  /// CUE 分轨结束毫秒；非 CUE 为 null。
  final int? endMs;

  /// CUE 路径（分轨引用整轨文件时）；非 CUE 为 null。
  final String? cuePath;

  /// 选源评分（无损 / 码率 / 采样率 / 位深推导）。
  final int qualityScore;

  /// 来源优先级（0 最高）；播放时按此顺序选源。
  final int priority;

  /// 是否为文件源来源。
  bool get isFileSource => originKind == kOriginKindFile;

  /// 宿主去重键：完全由本来源自己的字段拼出，不查插件、不落盘。
  ///
  /// 规则只有一条：**`sourceKey` 一致即视为同一份曲目 id**，与插件格式无关。
  ///
  /// - 有 `sourceKey`：`kg:123` —— 多个声明 `kg` 的插件视为同一首；
  /// - 没有 `sourceKey`（MusicFree / LX）：`<pluginId>:123`，插件内隔离；
  /// - 文件源 CUE 分轨：`file:<path>#<startMs>`，同一整轨文件的不同区间是
  ///   不同曲目（[originKey] 仍保留 `file:<path>` 落库，见 `track_sources`）。
  String get identity {
    final base = originKey.isNotEmpty
        ? originKey
        : id.isEmpty
        ? ''
        : _pluginIdentity;
    if (base.isEmpty) return '';
    // CUE 分轨（即使第一轨 startMs = 0）与整轨是不同曲目。
    if (isFileSource && (startMs > 0 || (cuePath ?? '').isNotEmpty)) {
      return '$base#$startMs';
    }
    return base;
  }

  String get _pluginIdentity {
    final key = sourceKey;
    if (key != null && key.isNotEmpty) return '$key:$id';
    final plugin = pluginId;
    if (plugin != null && plugin.isNotEmpty) return '$plugin:$id';
    return id;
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
    Map<String, Object?>? raw,
    List<TrackVariant>? variants,
    String? originKind,
    int? fileSourceId,
    int? fileId,
    String? filePath,
    String? originKey,
    int? startMs,
    int? endMs,
    String? cuePath,
    int? qualityScore,
    int? priority,
  }) => TrackSource(
    id: id ?? this.id,
    pluginId: pluginId ?? this.pluginId,
    sourceKey: sourceKey ?? this.sourceKey,
    raw: raw ?? this.raw,
    variants: variants ?? this.variants,
    originKind: originKind ?? this.originKind,
    fileSourceId: fileSourceId ?? this.fileSourceId,
    fileId: fileId ?? this.fileId,
    filePath: filePath ?? this.filePath,
    originKey: originKey ?? this.originKey,
    startMs: startMs ?? this.startMs,
    endMs: endMs ?? this.endMs,
    cuePath: cuePath ?? this.cuePath,
    qualityScore: qualityScore ?? this.qualityScore,
    priority: priority ?? this.priority,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    if (pluginId != null) 'pluginId': pluginId,
    if (sourceKey != null) 'sourceKey': sourceKey,
    'raw': raw,
    if (variants.isNotEmpty) 'variants': [for (final v in variants) v.toJson()],
    if (originKind != kOriginKindPlugin) 'originKind': originKind,
    if (fileSourceId != null) 'fileSourceId': fileSourceId,
    if (fileId != null) 'fileId': fileId,
    if (filePath != null) 'filePath': filePath,
    if (originKey.isNotEmpty) 'originKey': originKey,
    if (startMs != 0) 'startMs': startMs,
    if (endMs != null) 'endMs': endMs,
    if (cuePath != null) 'cuePath': cuePath,
    if (qualityScore != 0) 'qualityScore': qualityScore,
    if (priority != 0) 'priority': priority,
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
      raw: rawPayload is Map
          ? <String, Object?>{
              for (final entry in rawPayload.entries)
                '${entry.key}': entry.value,
            }
          : const <String, Object?>{},
      variants: rawVariants is List
          ? [for (final item in rawVariants) ?TrackVariant.fromJson(item)]
          : const <TrackVariant>[],
      originKind: _textOf(raw['originKind']).isEmpty
          ? kOriginKindPlugin
          : _textOf(raw['originKind']),
      fileSourceId: _intOf(raw['fileSourceId']),
      fileId: _intOf(raw['fileId']),
      filePath: _textOf(raw['filePath']).isEmpty
          ? null
          : _textOf(raw['filePath']),
      originKey: _textOf(raw['originKey']),
      startMs: _intOf(raw['startMs']) ?? 0,
      endMs: _intOf(raw['endMs']),
      cuePath: _textOf(raw['cuePath']).isEmpty ? null : _textOf(raw['cuePath']),
      qualityScore: _intOf(raw['qualityScore']) ?? 0,
      priority: _intOf(raw['priority']) ?? 0,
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

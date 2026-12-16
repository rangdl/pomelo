import 'dart:convert';

import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../domain/plugin_record.dart';
import '../domain/source_keys.dart' as source_keys;
import 'raw_utils.dart';

/// 一次转换所需的插件来源信息。
///
/// 适配器不直接依赖完整的 [PluginRecord]，运行时把需要的最小上下文放进这里，
/// 便于单测构造，也避免兼容层反向依赖插件注册表。
class TrackOrigin {
  const TrackOrigin({
    required this.pluginId,
    required this.platform,
    this.primarySourceKey,
    this.isPm = false,
  });

  /// 宿主内稳定的插件 id。
  final String pluginId;

  /// 插件对外声明的平台名（MusicFree 的 `platform` 契约字段）。
  final String platform;

  /// 插件的主音源 key；聚合插件为空。
  final String? primarySourceKey;

  /// 是否 PM 插件。
  ///
  /// 仅用于判定「来源是否由宿主生成」，**不参与 identity 计算**：
  /// identity 只看 `sourceKey` 是否非空（见 [TrackSource.identity]）。
  final bool isPm;

  factory TrackOrigin.of(PluginRecord plugin) {
    return TrackOrigin(
      pluginId: plugin.id,
      platform: plugin.platform,
      primarySourceKey: source_keys.primarySourceKey(plugin),
      isPm: plugin.isPm,
    );
  }
}

/// 把插件返回的曲目条目归一成宿主 [Track]。
///
/// 插件字段差异全部在这里消化；插件原始条目进 [TrackSource.raw]（含
/// MusicFree 的 `platform` 契约字段），供兼容层在调用插件前还原。
/// UI 与状态层禁止读取 raw。
Track trackFromPlugin(Map raw, {required TrackOrigin origin}) {
  final sourceKey = _sourceKeyOf(raw, origin);
  // LX 生态常用 songmid / mid，其余平台用 id。
  final id = firstText(raw, const ['id', 'songmid', 'mid', 'songId', 'hash']);
  final pluginId = origin.pluginId.isEmpty ? null : origin.pluginId;
  return Track(
    title: stripMarkup(firstText(raw, const ['title', 'name'])),
    artists: artistsOf(raw),
    album: stripMarkup(firstText(raw, const ['album', 'albumName'])),
    artwork: firstArtwork(raw),
    duration: durationOf(raw['duration'] ?? raw['interval']),
    genre: firstText(raw, const ['genre']),
    releaseDate: firstText(raw, const ['releaseDate', 'publishTime']),
    trackSources: [
      TrackSource(
        id: id,
        pluginId: pluginId,
        sourceKey: sourceKey,
        raw: {...asStringMap(raw), 'platform': origin.platform},
        variants: variantsOf(raw),
      ),
    ],
  );
}

/// 从插件条目的 `qualities` 字段解析音质档位。
///
/// 多数 MusicFree / LX 插件不声明档位，此时返回空列表——播放时按用户偏好
/// 直接调 `getMediaSource`，不伪造 variant。
List<TrackVariant> variantsOf(Map raw) {
  final declared = raw['qualities'];
  final out = <TrackVariant>[];
  final seen = <String>{};
  if (declared is Map) {
    for (final entry in declared.entries) {
      final key = qualityKeyOf('${entry.key}');
      if (key == null || !seen.add(key)) continue;
      final value = entry.value;
      final format = value is Map ? textOf(value['format']) : '';
      out.add(
        TrackVariant(qualityKey: key, format: format.isEmpty ? null : format),
      );
    }
  } else if (declared is List) {
    for (final item in declared) {
      final key = qualityKeyOf('$item');
      if (key == null || !seen.add(key)) continue;
      out.add(TrackVariant(qualityKey: key));
    }
  }
  // 按统一档位顺序排列，便于展示。
  out.sort(
    (a, b) => kQualityKeys
        .indexOf(a.qualityKey)
        .compareTo(kQualityKeys.indexOf(b.qualityKey)),
  );
  return out;
}

/// 把来源的原始条目编码成持久化用的不透明字符串。
///
/// 存储层（媒体库、备份）只搬运这个字符串，不解读内容：
/// 插件的原始格式只在兼容层里进出。
String rawToStorage(TrackSource source) => jsonEncode(source.raw);

/// 从不透明字符串还原来源的原始条目；损坏时降级为空 Map。
///
/// `raw` 被视为可丢弃缓存：解析失败不阻塞播放，需要时再按
/// `pluginId + id` 向插件补全。
Map<String, Object?> rawFromStorage(String text) {
  if (text.trim().isEmpty) return const <String, Object?>{};
  try {
    final decoded = jsonDecode(text);
    if (decoded is Map) {
      return <String, Object?>{
        for (final entry in decoded.entries) '${entry.key}': entry.value,
      };
    }
  } catch (_) {
    // 损坏的缓存直接丢弃。
  }
  return const <String, Object?>{};
}

/// 把「单曲详情」并回原条目，得到新宿主曲目。
///
/// 详情接口通常只回补字段（简介、时长、封面），缺的字段要沿用列表阶段的
/// 原条目；合并顺序因此是「原条目在前、详情覆盖在后」。
///
/// 放在兼容层的原因：合并必须读写原始条目，而这个口子按硬规则只允许
/// 兼容层碰。调用方（runtime 的 `getMusicInfo`）只看到 [Track] 进出。
Track mergeTrackDetail(Track track, Map detail, {required TrackOrigin origin}) {
  final merged = <String, dynamic>{
    ...asStringMap(track.primarySource?.raw ?? const <String, Object?>{}),
    for (final entry in detail.entries) '${entry.key}': entry.value,
  };
  return trackFromPlugin(merged, origin: origin);
}

/// 从已落盘的 JSON 还原 [Track]。
///
/// 只认当前格式：`trackSources` 必须是列表，`id` 是本地媒体库数字 id
/// （未入库时为 null）。旧格式（扁平来源字段 / 插件形状）直接视为非法，
/// 不在这里做兼容转换。
Track trackFromJson(Map json) {
  final sources = json['trackSources'];
  if (sources is! List) {
    throw const FormatException('曲目缺少 trackSources 列表');
  }
  return Track.fromJson(<String, dynamic>{
    for (final entry in json.entries) '${entry.key}': entry.value,
  });
}

/// [Track] 落盘用的 JSON。
Map<String, dynamic> trackToJson(Track track) => track.toJson();

/// 统一入口：读取落盘的曲目 JSON。格式不合规时抛 [FormatException]。
Track trackFromStored(Map json) => trackFromJson(json);

/// 宿主 [Track] 还原成插件可接受的条目。
///
/// 默认取首选来源；跨来源切换时传 [source] 指定具体来源。
/// 去掉旧版本遗留的宿主标记；`platform` 是 MusicFree 的公开契约字段，保留。
Map<String, dynamic> trackPayload(Track track, {TrackSource? source}) {
  final raw = (source ?? track.primarySource)?.raw ?? const <String, Object?>{};
  return <String, dynamic>{...raw}
    ..remove('_pluginId')
    ..remove('_sourceKey')
    ..remove('_identity')
    ..remove('lxSource');
}

/// 还原插件条目并写入音源 key（LX 兼容层需要 `sourceKey`）。
Map<String, dynamic> trackPayloadWithSource(
  Track track,
  String? sourceKey, {
  TrackSource? source,
}) {
  final payload = trackPayload(track, source: source);
  final key = sourceKey ?? (source ?? track.primarySource)?.sourceKey;
  if (key != null && key.isNotEmpty) payload['sourceKey'] = key;
  return payload;
}

String? _sourceKeyOf(Map raw, TrackOrigin origin) {
  final declared = textOf(raw['source']);
  if (declared.isNotEmpty) return declared;
  return origin.primarySourceKey;
}

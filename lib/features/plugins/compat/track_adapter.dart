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
    this.sharedSourceKeys = const <String>{},
  });

  /// 宿主内稳定的插件 id。
  final String pluginId;

  /// 插件对外声明的平台名（MusicFree 的 `platform` 契约字段）。
  final String platform;

  /// 插件的主音源 key；聚合插件为空。
  final String? primarySourceKey;

  /// 是否 PM 插件：决定 identity 的命名空间。
  ///
  /// MusicFree / LX 条目不带 `sourceKey`，identity 走 `pluginId:id`；
  /// PM 插件一律带 `sourceKey`，identity 走 `sourceKey:id`。
  final bool isPm;

  /// PM 声明的公共命名空间音源。
  final Set<String> sharedSourceKeys;

  factory TrackOrigin.of(PluginRecord plugin) {
    return TrackOrigin(
      pluginId: plugin.id,
      platform: plugin.platform,
      primarySourceKey: source_keys.primarySourceKey(plugin),
      isPm: plugin.isPm,
      sharedSourceKeys: {
        for (final source in plugin.sources)
          if (source.isShared) source.key,
      },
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
    id: id,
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
        // PM 插件的 sourceKey 一律视为共享命名空间（用户已确认：同 sourceKey
        // 的不同插件认为 id 语义一致）；MusicFree / LX 没有 sourceKey，
        // identity 走 pluginId:id，命名空间无意义。
        idSpace: origin.isPm && sourceKey != null && sourceKey.isNotEmpty
            ? SourceIdSpace.shared
            : SourceIdSpace.private,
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

/// 从已落盘的 JSON 还原 [Track]（新格式）。
Track trackFromJson(Map json) {
  final sources = json['trackSources'];
  if (sources is List) {
    return Track.fromJson(<String, dynamic>{
      for (final entry in json.entries) '${entry.key}': entry.value,
    });
  }
  // 兼容阶段 2 之前的「扁平来源字段」结构：把 pluginId/sourceKey/raw
  // 收成单条 TrackSource。
  final raw = json['raw'];
  final pluginId = textOf(json['pluginId']);
  final sourceKey = textOf(json['sourceKey']);
  final identity = textOf(json['identity']);
  final id = textOf(json['id']);
  // 旧格式没存 idSpace：identity 形如 `kg:123`（即 sourceKey:id）说明
  // 它是共享源，否则是私有。
  final idSpace =
      sourceKey.isNotEmpty &&
          identity.startsWith('$sourceKey:') &&
          identity != ''
      ? SourceIdSpace.shared
      : SourceIdSpace.private;
  return Track(
    id: id,
    title: textOf(json['title']),
    artists:
        (json['artists'] as List?)?.map((e) => '$e').toList() ??
        const <String>[],
    album: textOf(json['album']),
    artwork: textOf(json['artwork']),
    duration: durationOf(json['duration']),
    genre: textOf(json['genre']),
    releaseDate: textOf(json['releaseDate']),
    trackSources: id.isEmpty
        ? const <TrackSource>[]
        : [
            TrackSource(
              id: id,
              pluginId: pluginId.isEmpty ? null : pluginId,
              sourceKey: sourceKey.isEmpty ? null : sourceKey,
              idSpace: idSpace,
              raw: raw is Map ? asStringMap(raw) : const <String, Object?>{},
              variants: _legacyVariants(json),
            ),
          ],
  );
}

/// 旧格式里码率/格式是单值，收成一个档位（不猜测具体档位名）。
List<TrackVariant> _legacyVariants(Map json) {
  final bitrate = textOf(json['bitrate']);
  final format = textOf(json['format']);
  if (bitrate.isEmpty && format.isEmpty) return const <TrackVariant>[];
  return [
    TrackVariant(
      qualityKey: kQualityKeys.first,
      bitrate: int.tryParse(RegExp(r'\d+').firstMatch(bitrate)?.group(0) ?? ''),
      format: format.isEmpty ? null : format,
    ),
  ];
}

/// [Track] 落盘用的 JSON。
Map<String, dynamic> trackToJson(Track track) => track.toJson();

/// 读取一条历史数据（旧版本直接落盘的插件形状 Map），迁移成 [Track]。
///
/// 旧格式没有 `raw` 字段，来源信息写在 `_pluginId` / `_sourceKey` /
/// `_identity` / `lxSource` 里。迁移后这些宿主标记不再进入 raw。
Track trackFromLegacy(Map json) {
  final item = asStringMap(json)
    ..remove('_pluginId')
    ..remove('_sourceKey')
    ..remove('_identity')
    ..remove('lxSource');
  final pluginId = textOf(json['_pluginId']);
  final sourceKey = textOf(json['_sourceKey']).isNotEmpty
      ? textOf(json['_sourceKey'])
      : textOf(json['lxSource']);
  final identity = textOf(json['_identity']);
  final id = textOf(json['id']);
  final idSpace =
      sourceKey.isNotEmpty &&
          identity.startsWith('$sourceKey:') &&
          identity != ''
      ? SourceIdSpace.shared
      : SourceIdSpace.private;
  return Track(
    id: id,
    title: stripMarkup(firstText(json, const ['title', 'name'])),
    artists: artistsOf(json),
    album: stripMarkup(firstText(json, const ['album', 'albumName'])),
    artwork: firstArtwork(json),
    duration: durationOf(json['duration'] ?? json['interval']),
    genre: firstText(json, const ['genre']),
    releaseDate: firstText(json, const ['releaseDate', 'publishTime']),
    trackSources: id.isEmpty
        ? const <TrackSource>[]
        : [
            TrackSource(
              id: id,
              pluginId: pluginId.isEmpty ? null : pluginId,
              sourceKey: sourceKey.isEmpty ? null : sourceKey,
              idSpace: idSpace,
              raw: item,
              variants: _legacyVariants(json),
            ),
          ],
  );
}

/// 统一入口：优先按新格式读，缺少来源结构时按旧格式迁移。
Track trackFromStored(Map json) {
  if (json.containsKey('trackSources')) return trackFromJson(json);
  if (json.containsKey('raw')) return trackFromJson(json);
  return trackFromLegacy(json);
}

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

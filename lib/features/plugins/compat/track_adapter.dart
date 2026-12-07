import '../../../shared/models/track.dart';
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
/// 插件字段差异全部在这里消化；[Track.raw] 保存插件原始条目（含 MusicFree
/// 的 `platform` 契约字段），供兼容层在调用插件前还原，UI 与状态层禁止读取。
Track trackFromPlugin(Map raw, {required TrackOrigin origin}) {
  final sourceKey = _sourceKeyOf(raw, origin);
  // LX 生态常用 songmid / mid，其余平台用 id。
  final id = firstText(raw, const ['id', 'songmid', 'mid', 'songId', 'hash']);
  return Track(
    id: id,
    title: stripMarkup(firstText(raw, const ['title', 'name'])),
    artists: artistsOf(raw),
    album: stripMarkup(firstText(raw, const ['album', 'albumName'])),
    artwork: firstArtwork(raw),
    duration: durationOf(raw['duration'] ?? raw['interval']),
    genre: firstText(raw, const ['genre']),
    releaseDate: firstText(raw, const ['releaseDate', 'publishTime']),
    bitrate: firstText(raw, const ['bitrate']),
    format: firstText(raw, const ['format']),
    pluginId: origin.pluginId.isEmpty ? null : origin.pluginId,
    sourceKey: sourceKey,
    identity: _identityOf(raw, origin, sourceKey, id),
    raw: {...asStringMap(raw), 'platform': origin.platform},
  );
}

/// 把「单曲详情」并回原条目，得到新宿主曲目。
///
/// 详情接口通常只回补字段（简介、时长、封面），缺的字段要沿用列表阶段的
/// 原条目；合并顺序因此是「原条目在前、详情覆盖在后」。
///
/// 放在兼容层的原因：合并必须读写 [Track.raw]，而这个口子按硬规则只允许
/// 兼容层碰。调用方（runtime 的 `getMusicInfo`）只看到 [Track] 进出。
Track mergeTrackDetail(Track track, Map detail, {required TrackOrigin origin}) {
  final merged = <String, dynamic>{
    ...asStringMap(track.raw),
    for (final entry in detail.entries) '${entry.key}': entry.value,
  };
  return trackFromPlugin(merged, origin: origin);
}

/// 从已落盘的 JSON 还原 [Track]（新格式）。
Track trackFromJson(Map json) {
  final raw = json['raw'];
  return Track(
    id: textOf(json['id']),
    title: textOf(json['title']),
    artists:
        (json['artists'] as List?)?.map((e) => '$e').toList() ??
        const <String>[],
    album: textOf(json['album']),
    artwork: textOf(json['artwork']),
    duration: durationOf(json['duration']),
    genre: textOf(json['genre']),
    releaseDate: textOf(json['releaseDate']),
    bitrate: textOf(json['bitrate']),
    format: textOf(json['format']),
    pluginId: textOf(json['pluginId']).isEmpty
        ? null
        : textOf(json['pluginId']),
    sourceKey: textOf(json['sourceKey']).isEmpty
        ? null
        : textOf(json['sourceKey']),
    identity: textOf(json['identity']).isEmpty
        ? null
        : textOf(json['identity']),
    raw: raw is Map ? asStringMap(raw) : const <String, Object?>{},
  );
}

/// [Track] 落盘用的 JSON。
Map<String, dynamic> trackToJson(Track track) {
  return {
    'id': track.id,
    'title': track.title,
    'artists': track.artists,
    'album': track.album,
    'artwork': track.artwork,
    'duration': track.duration?.inMilliseconds,
    'genre': track.genre,
    'releaseDate': track.releaseDate,
    'bitrate': track.bitrate,
    'format': track.format,
    'pluginId': track.pluginId,
    'sourceKey': track.sourceKey,
    'identity': track.identity,
    'raw': track.raw,
  };
}

/// 读取一条历史数据（旧版本直接落盘的插件形状 Map），迁移成 [Track]。
///
/// 旧格式没有 `raw` 字段，来源信息写在 `_pluginId` / `_sourceKey` /
/// `_identity` / `lxSource` 里。迁移后这些宿主标记不再进入 [Track.raw]。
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
  return Track(
    id: textOf(json['id']),
    title: stripMarkup(firstText(json, const ['title', 'name'])),
    artists: artistsOf(json),
    album: stripMarkup(firstText(json, const ['album', 'albumName'])),
    artwork: firstArtwork(json),
    duration: durationOf(json['duration'] ?? json['interval']),
    genre: firstText(json, const ['genre']),
    releaseDate: firstText(json, const ['releaseDate', 'publishTime']),
    bitrate: firstText(json, const ['bitrate']),
    format: firstText(json, const ['format']),
    pluginId: pluginId.isEmpty ? null : pluginId,
    sourceKey: sourceKey.isEmpty ? null : sourceKey,
    identity: identity.isEmpty ? null : identity,
    raw: item,
  );
}

/// 统一入口：优先按新格式读，缺少 `raw` 时按旧格式迁移。
Track trackFromStored(Map json) {
  return json.containsKey('raw') ? trackFromJson(json) : trackFromLegacy(json);
}

/// 宿主 [Track] 还原成插件可接受的条目。
///
/// 去掉旧版本遗留的宿主标记；`platform` 是 MusicFree 的公开契约字段，保留。
Map<String, dynamic> trackPayload(Track track) {
  return <String, dynamic>{...track.raw}
    ..remove('_pluginId')
    ..remove('_sourceKey')
    ..remove('_identity')
    ..remove('lxSource');
}

/// 还原插件条目并写入音源 key（LX 兼容层需要 `sourceKey`）。
Map<String, dynamic> trackPayloadWithSource(Track track, String? sourceKey) {
  final payload = trackPayload(track);
  final key = sourceKey ?? track.sourceKey;
  if (key != null && key.isNotEmpty) payload['sourceKey'] = key;
  return payload;
}

String? _sourceKeyOf(Map raw, TrackOrigin origin) {
  final declared = textOf(raw['source']);
  if (declared.isNotEmpty) return declared;
  return origin.primarySourceKey;
}

String? _identityOf(Map raw, TrackOrigin origin, String? sourceKey, String id) {
  if (id.isEmpty) return null;
  if (!origin.isPm) return '${origin.pluginId}:$id';
  if (sourceKey == null || sourceKey.isEmpty) return null;
  return origin.sharedSourceKeys.contains(sourceKey)
      ? '$sourceKey:$id'
      : '${origin.pluginId}:$sourceKey:$id';
}

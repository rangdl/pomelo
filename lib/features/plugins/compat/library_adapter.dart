import 'dart:convert';

import '../../../shared/models/track.dart';
import '../../library/domain/library_item.dart';
import '../domain/plugin_record.dart';
import 'raw_utils.dart';
import 'track_adapter.dart';

/// 媒体库根（`getLibraryRoots` 返回项）。
class LibraryRoot {
  const LibraryRoot({required this.id, required this.name, this.type});

  final String id;
  final String name;
  final String? type;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    if (type != null) 'type': type,
  };
}

/// 服务器歌单摘要（`getLibraryPlaylists` 返回项）。
class LibraryPlaylistSummary {
  const LibraryPlaylistSummary({
    required this.id,
    required this.name,
    this.comment,
    this.trackCount,
  });

  final String id;
  final String name;
  final String? comment;
  final int? trackCount;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    if (comment != null) 'comment': comment,
    if (trackCount != null) 'trackCount': trackCount,
  };
}

/// 把 `getLibraryRoots` 的返回值归一。
List<LibraryRoot> libraryRootsFromPlugin(List<Map<String, dynamic>> raw) {
  final out = <LibraryRoot>[];
  for (final item in raw) {
    final id = firstText(item, const ['id', 'key', 'uuid']);
    final name = stripMarkup(firstText(item, const ['name', 'title']));
    if (id.isEmpty && name.isEmpty) continue;
    final type = firstText(item, const ['type']);
    out.add(
      LibraryRoot(
        id: id.isEmpty ? name : id,
        name: name.isEmpty ? id : name,
        type: type.isEmpty ? null : type,
      ),
    );
  }
  return out;
}

/// 把 `getLibraryPlaylists` 的返回值归一。
List<LibraryPlaylistSummary> libraryPlaylistsFromPlugin(
  List<Map<String, dynamic>> raw,
) {
  final out = <LibraryPlaylistSummary>[];
  for (final item in raw) {
    final id = firstText(item, const ['id', 'key', 'uuid']);
    final name = stripMarkup(firstText(item, const ['name', 'title']));
    if (id.isEmpty && name.isEmpty) continue;
    final comment = firstText(item, const ['comment', 'description']);
    out.add(
      LibraryPlaylistSummary(
        id: id.isEmpty ? name : id,
        name: name.isEmpty ? id : name,
        comment: comment.isEmpty ? null : comment,
        trackCount: intOf(item['trackCount'] ?? item['track_count']),
      ),
    );
  }
  return out;
}

/// 把插件曲目条目归一成统一的 [LibraryItem]（`originKind = plugin`）。
///
/// 在线音源与媒体服务器插件都走这里：前者来自 `search` / `getMusicInfo`，
/// 后者来自 `getLibraryTracks` / `getLibraryPlaylist`。原始条目放进
/// `pluginPayload` 原样透传，宿主其它层不解读。
LibraryItem libraryItemFromPlugin(
  Map raw, {
  required TrackOrigin origin,
  String? sourceKey,
}) {
  final track = trackFromPlugin(raw, origin: origin);
  final source = track.primarySource;
  final payload = <String, dynamic>{
    ...asStringMap(raw),
    'platform': origin.platform,
  };
  final albumId = firstText(raw, const ['albumId', 'album_id']);
  final composer = firstText(raw, const ['composer']);
  final lyricist = firstText(raw, const ['lyricist']);
  final albumArtist = firstText(raw, const ['albumArtist', 'album_artist']);
  final genres = _genresOf(raw);
  return LibraryItem(
    originKind: 'plugin',
    title: track.title,
    artists: track.artists,
    album: track.album.trim().isEmpty ? null : track.album.trim(),
    albumArtist: albumArtist.isEmpty ? null : albumArtist,
    genres: genres,
    year: intOf(raw['year']) ?? _yearOf(track.releaseDate),
    trackNo: intOf(raw['trackNo'] ?? raw['track_no']),
    discNo: intOf(raw['discNo'] ?? raw['disc_no']),
    duration: track.duration,
    composer: composer.isEmpty ? null : composer,
    lyricist: lyricist.isEmpty ? null : lyricist,
    artworkUrl: track.artwork.trim().isEmpty ? null : track.artwork.trim(),
    versionTag: _versionTagOf(track.title),
    pluginId: origin.pluginId,
    sourceKey: sourceKey ?? source?.sourceKey,
    externalId: source?.id ?? '',
    pluginPayload: jsonEncode(payload),
    albumIdHint: albumId.isEmpty ? null : albumId,
  );
}

/// 把宿主 [Track]（来自现有插件搜索/详情链路）适配成 [LibraryItem]。
///
/// 该路径不重新编码 raw：`pluginPayload` 由 [rawToStorage] 生成。
LibraryItem libraryItemFromTrack(
  Track track, {
  required String pluginId,
  String? sourceKey,
}) {
  final source = track.primarySource;
  final payload = source == null ? const <String, Object?>{} : source.raw;
  final payloadWithPlatform = <String, dynamic>{
    ...payload,
    'platform': payload['platform'] ?? '',
  };
  return LibraryItem(
    originKind: 'plugin',
    title: track.title,
    artists: track.artists,
    album: track.album.trim().isEmpty ? null : track.album.trim(),
    genres: track.genre.trim().isEmpty
        ? const <String>[]
        : [track.genre.trim()],
    year: track.year ?? _yearOf(track.releaseDate),
    trackNo: track.trackNo,
    discNo: track.discNo,
    duration: track.duration,
    composer: track.composer,
    lyricist: track.lyricist,
    artworkUrl: track.artwork.trim().isEmpty ? null : track.artwork.trim(),
    versionTag: _versionTagOf(track.title),
    pluginId: pluginId.isEmpty ? source?.pluginId : pluginId,
    sourceKey: sourceKey ?? source?.sourceKey,
    externalId: source?.id ?? '',
    pluginPayload: jsonEncode(payloadWithPlatform),
  );
}

/// 按插件记录判断是否支持 `library` 能力。
bool pluginSupportsLibrary(PluginRecord plugin) => plugin.supportsLibrary;

List<String> _genresOf(Map raw) {
  final rawGenre = raw['genres'] ?? raw['genre'];
  if (rawGenre is List) {
    return [
      for (final g in rawGenre)
        if (textOf(g).isNotEmpty) textOf(g),
    ];
  }
  final single = textOf(rawGenre);
  if (single.isEmpty) return const <String>[];
  // 多流派常见用 / , ; 分隔；只做展示级拆分，不拆歌手名。
  return single
      .split(RegExp(r'\s*[/,;]\s*'))
      .where((e) => e.isNotEmpty)
      .toList(growable: false);
}

int? _yearOf(String releaseDate) {
  final match = RegExp(r'(\d{4})').firstMatch(releaseDate);
  if (match == null) return null;
  final year = int.tryParse(match.group(1)!);
  if (year == null || year < 1000 || year > 9999) return null;
  return year;
}

String _versionTagOf(String title) {
  final lower = title.toLowerCase();
  if (RegExp(r'\b(live|现场|演唱会)\b').hasMatch(lower)) return 'live';
  if (RegExp(r'\b(instrumental|伴奏|纯音乐)\b').hasMatch(lower)) {
    return 'instrumental';
  }
  if (RegExp(r'\b(remix|dj)\b').hasMatch(lower)) return 'remix';
  if (RegExp(r'\b(remaster|重制|remastered)\b').hasMatch(lower)) {
    return 'remaster';
  }
  return '';
}

import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import 'raw_utils.dart';
import 'track_adapter.dart' show TrackOrigin;

/// 把插件返回的歌单 / 专辑 / 歌手条目归一成宿主 [MediaItem]。
///
/// 三类条目的字段差异在这里统一；[MediaItem.raw] 保留插件原始条目，
/// 供兼容层在进入详情前还原。
MediaItem mediaItemFromPlugin(
  Map raw, {
  required MediaKind kind,
  required TrackOrigin origin,
}) {
  final rawWithOrigin = <String, Object?>{
    ...asStringMap(raw),
    'platform': origin.platform,
  };
  final title = stripMarkup(
    firstText(raw, const ['title', 'name', 'albumName', 'sheetName']),
  );
  final artwork = firstArtwork(raw);
  final description = stripMarkup(
    firstText(raw, const ['description', 'desc', 'summary']),
  );
  final pluginId = origin.pluginId.isEmpty ? null : origin.pluginId;

  switch (kind) {
    case MediaKind.sheet:
      return SheetItem(
        id: firstText(raw, const ['id', 'sheetId']),
        title: title,
        artwork: artwork,
        description: description.isNotEmpty
            ? description
            : stripMarkup(
                firstText(raw, const ['creator', 'creatorName', 'author']),
              ),
        pluginId: pluginId,
        raw: rawWithOrigin,
        creator: stripMarkup(
          firstText(raw, const ['creator', 'creatorName', 'author']),
        ),
        trackCount: intOf(
          raw['trackCount'] ??
              raw['songCount'] ??
              raw['musicCount'] ??
              raw['total'],
        ),
      );
    case MediaKind.album:
      final artists = artistsOf(raw);
      final releaseDate = firstText(raw, const [
        'releaseDate',
        'publishTime',
        'date',
      ]);
      final artist = artists.where((e) => e.isNotEmpty).join('、');
      final subtitle = description.isNotEmpty
          ? description
          : [
              if (artist.isNotEmpty) artist,
              if (releaseDate.isNotEmpty) releaseDate,
            ].join(' · ');
      final artistId = firstText(raw, const [
        'artistId',
        'artist_id',
        'singerId',
      ]);
      return AlbumItem(
        id: firstText(raw, const ['id', 'albumId']),
        title: title,
        artwork: artwork,
        description: subtitle,
        pluginId: pluginId,
        raw: rawWithOrigin,
        artists: artists,
        artistId: artistId.isEmpty ? null : artistId,
        releaseDate: releaseDate,
      );
    case MediaKind.artist:
      final artistDescription = description.isNotEmpty
          ? description
          : stripMarkup(firstText(raw, const ['artist', 'singer']));
      return ArtistItem(
        id: firstText(raw, const ['id', 'artistId']),
        title: title,
        artwork: artwork,
        description: artistDescription,
        pluginId: pluginId,
        raw: rawWithOrigin,
      );
  }
}

/// 宿主 [MediaItem] 还原成插件条目。
Map<String, dynamic> mediaItemToPlugin(MediaItem item) {
  return <String, dynamic>{...item.raw}
    ..remove('_pluginId')
    ..remove('_sourceKey')
    ..remove('_identity')
    ..remove('lxSource');
}

/// 条目原始引用的只读快照（供收藏等宿主层原样保存，不解读内容）。
///
/// `MediaItem.raw` 只在 compat 层访问，宿主层通过本函数取得可序列化副本。
Map<String, Object?> mediaItemRawSnapshot(MediaItem item) =>
    Map<String, Object?>.from(item.raw);

/// 由专辑条目构造可进入详情的歌手条目（「查看歌手」跳转用）。
///
/// 专辑自带 `artistId` 才有意义；原始字段从专辑条目派生，避免 UI 拼插件字段。
ArtistItem? artistFromAlbum(AlbumItem album) {
  final artistId = album.artistId;
  if (artistId == null || artistId.isEmpty) return null;
  final name = album.artist;
  return ArtistItem(
    id: artistId,
    title: name,
    description: name,
    pluginId: album.pluginId,
    raw: {
      'id': artistId,
      'name': name,
      if (album.raw['platform'] != null) 'platform': album.raw['platform'],
    },
  );
}

/// 从曲目原始条目里取专辑 id。
///
/// 各插件把专辑 id 放在不同位置（网易 `extra.albumId`、酷狗 `extra.album_id`、
/// QQ `extra.albumMid`，部分 MusicFree 插件放顶层或嵌套 `al`/`album` 对象）。
/// 取不到时返回 null——宁可不出「查看专辑」入口，也不猜一个 id 去请求详情。
String? albumIdOfTrack(Track track) {
  final raw = track.primarySource?.raw;
  if (raw == null) return null;
  return _firstRawId(
    raw,
    const [
      'albumId',
      'album_id',
      'albumid',
      'albumMid',
      'albummid',
      'album_mid',
    ],
    nestedKeys: const ['al', 'album'],
  );
}

/// 从曲目原始条目里取歌手 id；只有一位歌手时才返回（多歌手无法确定去哪个）。
String? artistIdOfTrack(Track track) {
  final raw = track.primarySource?.raw;
  if (raw == null) return null;
  final direct = _firstRawId(
    raw,
    const [
      'artistId',
      'artist_id',
      'artistid',
      'artistMid',
      'artistmid',
      'singerId',
      'singer_id',
      'singerid',
    ],
    nestedKeys: const ['ar', 'artist'],
  );
  if (direct != null) return direct;
  final artists = raw['artists'];
  if (artists is List && artists.length == 1 && artists.first is Map) {
    final one = asStringMap(artists.first as Map);
    final id = firstText(one, const ['id', 'mid', 'artistId', 'singerId']);
    return id.isEmpty ? null : id;
  }
  return null;
}

/// 由宿主曲目构造可进入专辑详情的 [AlbumItem]（「查看专辑」菜单项）。
///
/// 仅在插件确实提供了专辑 id 与专辑名时可用，否则返回 null。
AlbumItem? albumFromTrack(Track track) {
  final id = albumIdOfTrack(track);
  final title = track.album.trim();
  if (id == null || id.isEmpty || title.isEmpty) return null;
  final platform = track.primarySource?.raw['platform'];
  return AlbumItem(
    id: id,
    title: title,
    artwork: track.artwork,
    description: track.artist,
    pluginId: track.pluginId,
    artists: track.artists,
    raw: {
      'id': id,
      'title': title,
      'name': title,
      'artists': track.artists,
      'cover': track.artwork,
      'platform': ?platform,
    },
  );
}

/// 由宿主曲目构造可进入歌手详情的 [ArtistItem]（「查看歌手」菜单项）。
ArtistItem? artistFromTrack(Track track) {
  final id = artistIdOfTrack(track);
  if (id == null || id.isEmpty) return null;
  final name = track.artists.isEmpty ? '' : track.artists.first.trim();
  if (name.isEmpty) return null;
  final platform = track.primarySource?.raw['platform'];
  return ArtistItem(
    id: id,
    title: name,
    description: name,
    pluginId: track.pluginId,
    raw: {'id': id, 'name': name, 'platform': ?platform},
  );
}

/// 曲目自带的分享链接（原始条目里的 `link` / `shareLink` / `shareUrl`）。
///
/// 只认 http(s) 的分享页链接，不拿 `url`：那是带签名与时效的音频直链，
/// 分享出去很快失效，也会泄露请求参数。没有就返回空串，分享文本只带
/// 标题与歌手。
String shareLinkOfTrack(Track track) {
  final raw = track.primarySource?.raw;
  if (raw == null) return '';
  final link = firstText(raw, const ['shareLink', 'link', 'shareUrl']);
  if (link.isEmpty) return '';
  final uri = Uri.tryParse(link);
  if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
    return '';
  }
  return link;
}

String? _firstRawId(
  Map raw,
  List<String> keys, {
  required List<String> nestedKeys,
}) {
  String? pick(Map source) {
    final hit = firstText(source, keys);
    if (hit.isNotEmpty) return hit;
    final extra = source['extra'];
    if (extra is Map) {
      final fromExtra = firstText(extra, keys);
      if (fromExtra.isNotEmpty) return fromExtra;
    }
    for (final key in nestedKeys) {
      final nested = source[key];
      if (nested is Map) {
        final fromNested = firstText(nested, const ['id', 'mid']);
        if (fromNested.isNotEmpty) return fromNested;
      }
    }
    return null;
  }

  return pick(raw);
}

/// 把推荐歌单的标签对象转成宿主条目。
///
/// 标签只用于二次查询，宿主展示标题与分组（`_group` 是宿主为分组加入的标记，
/// 不进入 [MediaItem.raw]）。
SheetItem sheetTagFromPlugin(Map raw, {required TrackOrigin origin}) {
  final tag = asStringMap(raw)..remove('_group');
  final group = stripMarkup(firstText(raw, const ['_group']));
  return SheetItem(
    id: firstText(raw, const ['id']),
    title: stripMarkup(firstText(raw, const ['title', 'name'])),
    description: group,
    pluginId: origin.pluginId.isEmpty ? null : origin.pluginId,
    raw: {...tag, 'platform': origin.platform},
  );
}

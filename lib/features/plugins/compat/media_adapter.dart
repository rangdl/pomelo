import '../../../shared/models/media_item.dart';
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

import 'track.dart';

/// 集合类条目的种类。
enum MediaKind { sheet, album, artist }

/// 推荐位分组：插件 `getRecommend` 返回的一组条目。
///
/// `title` 为空表示插件返回的是扁平 `Sheet[]`，宿主按「为你推荐」整体展示。
class RecommendGroup {
  const RecommendGroup({required this.title, required this.items});

  final String title;
  final List<MediaItem> items;
}

/// 集合类条目（歌单 / 专辑 / 歌手）的公共部分。
///
/// 只用于展示与进入详情，不参与取链。
sealed class MediaItem {
  const MediaItem({
    required this.id,
    required this.title,
    this.artwork = '',
    this.description = '',
    this.pluginId,
    this.raw = const <String, Object?>{},
  });

  /// 条目在所属插件内的唯一 id。
  final String id;

  /// 名称：歌单名 / 专辑名 / 歌手名。
  final String title;

  /// 封面（歌手为头像）。
  final String artwork;

  /// 副标题：歌单简介 / 「歌手 · 发行日期」/ 歌手简介。
  /// 具体拼接规则由兼容层决定，宿主只负责展示这一行。
  final String description;

  /// 来源插件 id，进入详情时用来找回插件。
  final String? pluginId;

  /// 插件原始数据（不透明），仅兼容层在调用插件详情方法前读取。
  final Map<String, Object?> raw;

  MediaKind get kind;
}

/// 歌单。
final class SheetItem extends MediaItem {
  const SheetItem({
    required super.id,
    required super.title,
    super.artwork,
    super.description,
    super.pluginId,
    super.raw,
    this.creator = '',
    this.trackCount,
  });

  /// 创建者 / 作者（展示用）。
  final String creator;

  /// 歌曲数，部分插件不提供。
  final int? trackCount;

  @override
  MediaKind get kind => MediaKind.sheet;
}

/// 专辑。
final class AlbumItem extends MediaItem {
  const AlbumItem({
    required super.id,
    required super.title,
    super.artwork,
    super.description,
    super.pluginId,
    super.raw,
    this.artists = const <String>[],
    this.artistId,
    this.releaseDate = '',
  });

  /// 专辑歌手列表（展示用）。
  final List<String> artists;

  /// 歌手 id：宿主「查看歌手」跳转用，部分插件不提供。
  final String? artistId;

  /// 发行日期（各平台格式不一，保持字符串展示）。
  final String releaseDate;

  /// 展示用歌手字符串。
  String get artist =>
      artists.where((e) => e.isNotEmpty).join(Track.artistSeparator);

  @override
  MediaKind get kind => MediaKind.album;
}

/// 歌手。
final class ArtistItem extends MediaItem {
  const ArtistItem({
    required super.id,
    required super.title,
    super.artwork,
    super.description,
    super.pluginId,
    super.raw,
  });

  /// 语义别名：等价于 title。
  String get name => title;

  @override
  MediaKind get kind => MediaKind.artist;
}

/// 本地音乐库浏览用的摘要模型与排序方式。
///
/// 这里只描述「带本地来源的已入库曲目」（文件源扫描 + 边听边存归档），
/// 不涉及插件在线内容；查询实现见 `data/track_library_repository.dart`。
library;

/// 本地库曲目排序方式。
///
/// 标题排序走 `tracks.title_sort_key`（当前为归一化标题，拼音排序后续再补）。
/// 评分排序读 `track_user_state.rating`，未评分排在最后。
enum LocalTrackSort {
  title('标题'),
  artist('歌手'),
  album('专辑'),
  addedAt('加入时间'),
  rating('评分');

  const LocalTrackSort(this.label);

  /// 界面展示用的中文标签。
  final String label;
}

/// 本地库专辑摘要（只统计带本地来源的曲目）。
class LocalAlbum {
  const LocalAlbum({
    required this.id,
    required this.title,
    this.artist = '',
    this.artwork = '',
    this.trackCount = 0,
    this.year,
  });

  final int id;
  final String title;

  /// 展示用艺人（专辑内第一首本地曲目的主歌手）。
  final String artist;

  /// 封面 URL；专辑本身没有封面时回落到首曲封面，仍为空表示无封面。
  final String artwork;

  /// 该专辑下的本地曲目数。
  final int trackCount;

  final int? year;
}

/// 本地库歌手摘要（只统计以该歌手为主歌手的本地曲目）。
class LocalArtist {
  const LocalArtist({
    required this.id,
    required this.name,
    this.artwork = '',
    this.trackCount = 0,
  });

  final int id;
  final String name;

  /// 封面 URL；歌手本身没有头像时回落到其首曲封面。
  final String artwork;

  /// 该歌手名下的本地曲目数。
  final int trackCount;
}

/// 本地库流派摘要（只统计带本地来源的曲目）。
class LocalGenre {
  const LocalGenre({required this.id, required this.name, this.trackCount = 0});

  final int id;
  final String name;

  /// 该流派下的本地曲目数。
  final int trackCount;
}

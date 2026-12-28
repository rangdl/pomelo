import 'track_source.dart';

/// 宿主曲目模型：曲目本身的全部展示元数据，以及宿主内路由所需信息。
///
/// 该模型只描述宿主需要的数据，不包含任何插件契约字段；
/// 插件数据与宿主数据之间的转换由插件兼容层负责。
///
/// 一首歌可以有多个播放来源（[trackSources]）：同一个曲目从酷狗和 QQ 音乐
/// 各进来一次，就是一条 [Track] 挂两条 [TrackSource]。来源相关的字段
/// （插件 id、音源 key、原始条目、码率格式）都在 [TrackSource] 上。
class Track {
  const Track({
    this.id,
    this.uid,
    required this.title,
    this.artists = const <String>[],
    this.album = '',
    this.artwork = '',
    this.duration,
    this.genre = '',
    this.releaseDate = '',
    this.trackSources = const <TrackSource>[],
    this.albumId,
    this.trackNo,
    this.discNo,
    this.year,
    this.composer,
    this.lyricist,
  });

  /// 本地媒体库主键（`tracks.id`）。
  ///
  /// 插件返回的曲目尚未入库，为 null；入库后由媒体库实体填充。
  /// 插件自己的曲目 id 在 [TrackSource.id] 上，不在 Track 上。
  final int? id;

  /// 跨设备稳定标识（UUIDv4，`tracks.uid`）。
  final String? uid;

  /// 歌名。
  final String title;

  /// 歌手列表。多歌手来源全量保留；单字符串来源按一项保存，
  /// 不按 "&"、"/" 拆分，避免误伤名字本身带符号的歌手。
  final List<String> artists;

  /// 专辑名。
  final String album;

  /// 封面 URL。
  final String artwork;

  /// 时长；插件给秒或毫秒，由兼容层统一换算；null 表示未知。
  final Duration? duration;

  /// 流派，可为空。
  final String genre;

  /// 发行日期（各平台格式不一，保持展示字符串）。
  final String releaseDate;

  /// 播放来源，按优先级排序。至少一条；为空表示该曲目只有元信息、无法播放。
  final List<TrackSource> trackSources;

  /// 专辑实体 id（`tracks.album_id`）。
  final int? albumId;

  /// 专辑内曲目序号。
  final int? trackNo;

  /// 碟号。
  final int? discNo;

  /// 发行年份（`tracks.year`）；[releaseDate] 有值时由它派生展示。
  final int? year;

  /// 作曲。
  final String? composer;

  /// 作词。
  final String? lyricist;

  /// 多歌手连接符：宿主展示配置，全局只改这一处。
  static const String artistSeparator = '、';

  /// 展示用歌手字符串。
  String get artist => artists.where((e) => e.isNotEmpty).join(artistSeparator);

  /// 首选的播放来源。
  ///
  /// 播放层按此顺序选源；UI 的详情展示（码率/格式/音源）也读它。
  TrackSource? get primarySource =>
      trackSources.isEmpty ? null : trackSources.first;

  /// 宿主去重键：取首选来源的 identity。
  ///
  /// 保留在 [Track] 上是为了让队列 / 收藏 / 搜索结果去重的调用点不必知道
  /// [TrackSource] 的存在；语义完全由来源决定，`Track` 自己不参与计算。
  String get identity => primarySource?.identity ?? '';

  /// 首选来源的插件 id。
  ///
  /// **兼容 getter**：来源字段已迁到 [TrackSource]，这里只是转手首选来源，
  /// 让播放 / UI 层不必到处判空。新代码应优先用 [primarySource]。
  String? get pluginId => primarySource?.pluginId;

  /// 首选来源的音源 key。
  ///
  /// 同上，兼容 getter。
  String? get sourceKey => primarySource?.sourceKey;

  /// 首选来源的插件原始条目。
  ///
  /// **只允许 compat 层读取**（架构硬规则 3）。这里保留是为了让兼容层
  /// 内部少改；UI / 播放 / 存储层不得触碰。
  Map<String, Object?> get raw =>
      primarySource?.raw ?? const <String, Object?>{};

  /// 某插件提供的来源（跨插件兜底、切换来源时用）。
  TrackSource? sourceOfPlugin(String pluginId) {
    for (final source in trackSources) {
      if (source.pluginId == pluginId) return source;
    }
    return null;
  }

  /// 合并两条曲目：展示字段只补空不覆盖，来源按 identity 去重后追加。
  ///
  /// 入库时命中已有曲目后调用。顺序很重要：已有值必须保留，否则同一首歌
  /// 合并后标题会被另一个来源冲掉。
  Track mergeWith(Track next) {
    final seen = <String>{for (final s in trackSources) s.identity};
    final merged = <TrackSource>[...trackSources];
    for (final source in next.trackSources) {
      if (source.identity.isEmpty || seen.add(source.identity)) {
        merged.add(source);
      }
    }
    return Track(
      id: id,
      uid: uid,
      title: title.trim().isNotEmpty ? title : next.title,
      artists: artists.isNotEmpty ? artists : next.artists,
      album: album.trim().isNotEmpty ? album : next.album,
      artwork: artwork.trim().isNotEmpty ? artwork : next.artwork,
      duration: duration ?? next.duration,
      genre: genre.trim().isNotEmpty ? genre : next.genre,
      releaseDate: releaseDate.trim().isNotEmpty
          ? releaseDate
          : next.releaseDate,
      trackSources: List.unmodifiable(merged),
      albumId: albumId ?? next.albumId,
      trackNo: trackNo ?? next.trackNo,
      discNo: discNo ?? next.discNo,
      year: year ?? next.year,
      composer: (composer ?? '').trim().isNotEmpty ? composer : next.composer,
      lyricist: (lyricist ?? '').trim().isNotEmpty ? lyricist : next.lyricist,
    );
  }

  /// 覆盖指定字段，用于补全详情等场景。
  Track copyWith({
    int? id,
    String? uid,
    String? title,
    List<String>? artists,
    String? album,
    String? artwork,
    Duration? duration,
    String? genre,
    String? releaseDate,
    List<TrackSource>? trackSources,
    int? albumId,
    int? trackNo,
    int? discNo,
    int? year,
    String? composer,
    String? lyricist,
  }) {
    return Track(
      id: id ?? this.id,
      uid: uid ?? this.uid,
      title: title ?? this.title,
      artists: artists ?? this.artists,
      album: album ?? this.album,
      artwork: artwork ?? this.artwork,
      duration: duration ?? this.duration,
      genre: genre ?? this.genre,
      releaseDate: releaseDate ?? this.releaseDate,
      trackSources: trackSources ?? this.trackSources,
      albumId: albumId ?? this.albumId,
      trackNo: trackNo ?? this.trackNo,
      discNo: discNo ?? this.discNo,
      year: year ?? this.year,
      composer: composer ?? this.composer,
      lyricist: lyricist ?? this.lyricist,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    if (uid != null) 'uid': uid,
    'title': title,
    'artists': artists,
    'album': album,
    'artwork': artwork,
    'duration': duration?.inMilliseconds,
    'genre': genre,
    'releaseDate': releaseDate,
    'trackSources': [for (final s in trackSources) s.toJson()],
    if (albumId != null) 'albumId': albumId,
    if (trackNo != null) 'trackNo': trackNo,
    if (discNo != null) 'discNo': discNo,
    if (year != null) 'year': year,
    if (composer != null) 'composer': composer,
    if (lyricist != null) 'lyricist': lyricist,
  };

  static Track fromJson(Map<String, dynamic> json) {
    final rawSources = json['trackSources'];
    final rawId = json['id'];
    return Track(
      id: rawId is int ? rawId : int.tryParse('${rawId ?? ''}'),
      uid: _textOf(json['uid']).isEmpty ? null : _textOf(json['uid']),
      title: _textOf(json['title']),
      artists:
          (json['artists'] as List?)?.map((e) => '$e').toList() ??
          const <String>[],
      album: _textOf(json['album']),
      artwork: _textOf(json['artwork']),
      duration: _durationOf(json['duration']),
      genre: _textOf(json['genre']),
      releaseDate: _textOf(json['releaseDate']),
      trackSources: rawSources is List
          ? [for (final item in rawSources) ?TrackSource.fromJson(item)]
          : const <TrackSource>[],
      albumId: _intOrNull(json['albumId']),
      trackNo: _intOrNull(json['trackNo']),
      discNo: _intOrNull(json['discNo']),
      year: _intOrNull(json['year']),
      composer: _textOf(json['composer']).isEmpty
          ? null
          : _textOf(json['composer']),
      lyricist: _textOf(json['lyricist']).isEmpty
          ? null
          : _textOf(json['lyricist']),
    );
  }
}

int? _intOrNull(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.round();
  return int.tryParse('$value'.trim());
}

String _textOf(Object? value) {
  if (value == null) return '';
  final text = '$value'.trim();
  if (text == 'null' || text == 'undefined') return '';
  return text;
}

Duration? _durationOf(Object? value) {
  if (value == null) return null;
  if (value is Duration) return value;
  final ms = value is num ? value.round() : num.tryParse('$value');
  if (ms == null || ms <= 0) return null;
  return Duration(milliseconds: ms.round());
}

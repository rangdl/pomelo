/// 宿主曲目模型：曲目本身的全部展示元数据，以及宿主内路由所需信息。
///
/// 该模型只描述宿主需要的数据，不包含任何插件契约字段；
/// 插件数据与宿主数据之间的转换由插件兼容层负责。
class Track {
  const Track({
    required this.id,
    required this.title,
    this.artists = const <String>[],
    this.album = '',
    this.artwork = '',
    this.duration,
    this.genre = '',
    this.releaseDate = '',
    this.bitrate = '',
    this.format = '',
    this.pluginId,
    this.sourceKey,
    this.identity,
    this.raw = const <String, Object?>{},
  });

  /// 曲目在所属插件内的唯一 id。
  final String id;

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

  /// 码率描述，如 "320kbps"，可为空。
  final String bitrate;

  /// 格式描述，如 "mp3" / "flac"，可为空。
  final String format;

  /// 来源插件 id：宿主用它找回对应插件做取链/详情。
  final String? pluginId;

  /// 音源标识：宿主跨插件兜底时用于匹配同源曲目。
  final String? sourceKey;

  /// 宿主去重键：队列、收藏、历史判断“是否同一首”用。
  /// 由兼容层按宿主规则生成一次，之后宿主只读。
  final String? identity;

  /// 插件原始数据（不透明）。仅插件兼容层在 host → plugin 时读取；
  /// UI 与状态层禁止访问。
  final Map<String, Object?> raw;

  /// 多歌手连接符：宿主展示配置，全局只改这一处。
  static const String artistSeparator = '、';

  /// 展示用歌手字符串。
  String get artist => artists.where((e) => e.isNotEmpty).join(artistSeparator);

  /// 覆盖指定字段，用于补全详情等场景。
  Track copyWith({
    String? id,
    String? title,
    List<String>? artists,
    String? album,
    String? artwork,
    Duration? duration,
    String? genre,
    String? releaseDate,
    String? bitrate,
    String? format,
    String? pluginId,
    String? sourceKey,
    String? identity,
    Map<String, Object?>? raw,
  }) {
    return Track(
      id: id ?? this.id,
      title: title ?? this.title,
      artists: artists ?? this.artists,
      album: album ?? this.album,
      artwork: artwork ?? this.artwork,
      duration: duration ?? this.duration,
      genre: genre ?? this.genre,
      releaseDate: releaseDate ?? this.releaseDate,
      bitrate: bitrate ?? this.bitrate,
      format: format ?? this.format,
      pluginId: pluginId ?? this.pluginId,
      sourceKey: sourceKey ?? this.sourceKey,
      identity: identity ?? this.identity,
      raw: raw ?? this.raw,
    );
  }
}

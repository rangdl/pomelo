import '../../../shared/models/track.dart';
import '../../filesource/domain/file_source.dart';

/// 代理取流回调：按文件源 id + 相对路径读取字节区间。
///
/// 由上层注入（文件源仓库不在代理层依赖）。返回 null 表示文件源不存在或
/// 文件不可读；`range` 为空表示整文件。
typedef FileSourceReadHandler = Future<FileRangeStream?> Function(
  int fileSourceId,
  String path, {
  ByteRange? range,
});

/// 文件源元数据回调：按文件源 id + 相对路径取元数据（不存在返回 null）。
///
/// 注入后代理先 stat 拿总长度，再只发一次带 Range 的读取，避免为了探测
/// 总长度把整文件流打开一遍（WebDAV 会因此多下一遍整文件）。
typedef FileSourceStatHandler = Future<FileEntry?> Function(
  int fileSourceId,
  String path,
);

/// 一次代理请求解析出的资源描述。
///
/// 由 URL 里的音乐信息 / 文件路径当场构造，不再保存在全局登记表里：
/// URL 稳定，长时间后台或重启后按同样的音乐信息仍能得到同一条地址。
class RemoteEntry {
  RemoteEntry({
    required this.url,
    required this.cacheId,
    this.headers,
    this.contentType,
    this.localOnly = false,
    this.cacheKey,
    this.localPath,
    this.fileSourceId,
    this.filePath,
    this.startMs = 0,
    this.endMs,
    this.track,
  });

  final String url;

  /// 磁盘缓存文件名（音频按曲目稳定、封面按远端地址稳定）。
  final String cacheId;
  final Map<String, String>? headers;

  /// 已知的 MIME（来自缓存时的上游响应）；仅在纯本地命中时使用。
  /// 落盘成功时回写，避免本地命中一律猜成 audio/mpeg。
  String? contentType;

  /// 只从本地读，绝不回源（已完整落盘的音频）。
  final bool localOnly;

  /// 曲目缓存键（新式虚拟路径才有，用于淘汰链接缓存 / 上报进度）。
  final String? cacheKey;

  /// 本地音乐库归档文件的绝对路径。
  ///
  /// 「边听边存」把缓存归档进用户目录后，播放器仍然只认 127.0.0.1 的代理
  /// 地址（以后 DLNA 也需要 HTTP 源），由代理直接读这个文件提供 Range 服务。
  /// 与 [cacheId] 二选一：非空时优先读它。
  final String? localPath;

  /// 文件源来源：文件源 id 与相对路径（`files.path`），由代理调用
  /// `FileSource.openRead` 转发 Range 流。
  final int? fileSourceId;
  final String? filePath;

  /// CUE 分轨区间（毫秒）；非 CUE 为 0 / null。
  final int startMs;
  final int? endMs;

  /// 是否文件源来源。
  bool get isFileSource => fileSourceId != null && (filePath ?? '').isNotEmpty;

  /// 本次请求对应的曲目（取链、声明时长、归档认领用）；纯直链 / 封面可为空。
  final TrackRef? track;
}

/// 代理端反查到的曲目：只带取链需要的最小信息。
class TrackRef {
  const TrackRef({
    required this.item,
    required this.quality,
    this.auto = false,
  });

  final Track item;
  final String quality;

  /// 是否为「顺序播放自动切歌」触发的取链。
  ///
  /// 连续失败计数只对这种场景生效：用户手动点播失败不该把整条队列停掉。
  /// 代理自己取链时就知道这一点，不必再让播放器事后补报。
  final bool auto;
}

/// 一次取链结果（代理只关心「能播的地址 + 必要的请求头」）。
class ProxiedSource {
  const ProxiedSource(
    this.url, [
    this.headers,
    this.cacheable = true,
    this.actualQuality,
  ]);

  final String url;
  final Map<String, String>? headers;

  /// 是否允许写入宿主链接缓存：插件声明 `cacheControl: "no-store"` 时为 false。
  final bool cacheable;

  /// 插件回填的实际音质（降级后可能低于请求档位）；未声明时为 null。
  ///
  /// 音频缓存键用它替代请求档位，避免「请求无损但只拿到 320k」时把低档
  /// 内容缓存到无损键下。链接缓存仍按请求档位建键，保证命中稳定。
  final String? actualQuality;
}

/// 缓存命中情况，用于 UI 显示「加载缓存」之类的文案。
enum MediaCacheHit {
  /// 音频文件已完整落盘，直接本地播放。
  file,

  /// 命中播放链接缓存，正在向上游请求。
  link,
}

/// 按 URL 里的音乐信息还原曲目（由上层注入）。
///
/// 已入库曲目优先用 [trackId] 查库；未入库曲目用 [identity] 查当前播放
/// 上下文，最后可按 [cacheKey] 在当前队列里匹配。返回 null 表示找不到，
/// 代理会回退到自己的运行期曲目上下文。
typedef MediaTrackLookup = Future<Track?> Function({
  required String cacheKey,
  String? identity,
  int? trackId,
});

/// 代理取链解析器：把「取链 + 兜底」下沉到代理层时由上层注入。
///
/// [onProgress] 用于上报阶段文案（如「兜底流程启动，当前尝试 XXX」）。
typedef MediaTrackResolver = Future<ProxiedSource?> Function(
  Track item,
  String quality, {
  required void Function(MediaResolveProgress progress) onProgress,
});

/// 取链过程中的进度，供 UI 展示。
///
/// 这些进度**统一由代理上报**：播放器不知道一首歌是命中缓存、走链接缓存
/// 还是现取链，也不该自己猜。代理是唯一知道「这一请求走到了哪一步」的层，
/// 文案就由它给出。
sealed class MediaResolveProgress {
  const MediaResolveProgress();
}

/// 命中本地完整缓存，直接读盘。
class CacheFileProgress extends MediaResolveProgress {
  const CacheFileProgress();
}

/// 命中播放链接缓存，正在向上游请求。
class CacheLinkProgress extends MediaResolveProgress {
  const CacheLinkProgress();
}

/// 上游判定链接过期，准备重新取链。
class LinkExpiredProgress extends MediaResolveProgress {
  const LinkExpiredProgress();
}

/// 正在尝试某个插件取链（兜底时带上插件名）。
class ResolvingProgress extends MediaResolveProgress {
  const ResolvingProgress({this.pluginName, this.index, this.total});

  final String? pluginName;
  final int? index;
  final int? total;
}

/// 取链彻底失败（兜底全走完仍拿不到地址）。
class ResolveFailedProgress extends MediaResolveProgress {
  const ResolveFailedProgress({this.error, this.auto = false});

  /// 原始失败原因（typed 错误，供播放层分类提示与决定是否自愈）。
  final Object? error;

  /// 是否来自「顺序播放自动切歌」。
  final bool auto;
}

import '../../../shared/media/media_contract.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/settings/audio_quality.dart';
import '../domain/playback_ports.dart';
import '../domain/playback_target.dart';
import '../domain/resolved_source.dart';
import 'source_resolver.dart';

/// 来源规划：根据曲目选择播放地址并构造交给播放目标的媒体请求。
///
/// 播放路径固定为四选一：本地音乐库归档 → 文件源 → 代理登记曲目 →
/// 直连回退（代理不可用时）。这里只负责「构造地址」，不做任何网络/取链
/// 等待，满足 ARCHITECTURE.md §6.5 的固定形态。
class SourcePlanner {
  SourcePlanner(this._resolver);

  final SourceResolver _resolver;

  /// 曲目稳定缓存键（委托给取链服务的同一套规则）。
  String mediaKey(
    Track item, [
    AudioQuality? quality,
    TrackSource? source,
    String? actualQuality,
  ]) => _resolver.mediaKey(item, quality, source, actualQuality);

  /// 该曲目是否走本地代理（有来源插件 id，或带文件源来源）。
  bool canProxyTrack(Track item) {
    final owner = item.pluginId ?? '';
    if (owner.isNotEmpty) return true;
    return item.trackSources.any((s) => s.isFileSource);
  }

  /// 远端地址是否适合交给本地代理转发。
  bool canProxyUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && (uri.isScheme('http') || uri.isScheme('https'));
  }

  /// 本地音乐库归档文件对应的代理地址；文件缺失/不可用时返回 null。
  String? localSourceUrl(Track item, PlaybackProxy? proxy) {
    if (proxy == null) return null;
    final local = item.sourceOfPlugin(kLocalPluginId);
    if (local == null || local.id.isEmpty) return null;
    return proxy.localFileUrl(local.id);
  }

  /// 文件源来源对应的解析结果（只登记与构造地址，不做 IO 预检查）。
  ResolvedSource? fileSourceResolved(Track item, PlaybackProxy? proxy) {
    if (proxy == null) return null;
    final fileSources =
        item.trackSources
            .where((s) => s.isFileSource && s.pluginId != kLocalPluginId)
            .toList()
          ..sort((a, b) => a.priority.compareTo(b.priority));
    if (fileSources.isEmpty) return null;
    final source = fileSources.first;
    final fileSourceId = source.fileSourceId;
    final path = source.filePath ?? '';
    if (fileSourceId == null || path.isEmpty) return null;
    final url = proxy.fileSourceUrl(
      mediaKey(item),
      fileSourceId: fileSourceId,
      path: path,
      startMs: source.startMs,
      endMs: source.endMs,
    );
    if (url == null) return null;
    return ResolvedSource(
      url,
      null,
      null,
      null,
      source.identity,
      null,
      fileSourceId,
      path,
      source.startMs,
      source.endMs,
    );
  }

  /// 把解析结果整理成交给播放目标的 [PlaybackMedia]。
  ///
  /// 播放器永远只连 127.0.0.1：本地归档与文件源走代理，远端直链在代理
  /// 可用时也生成虚拟路径；只有代理不可用/非 http 地址才直连远端。
  PlaybackMedia buildMedia(
    Track item,
    ResolvedSource source,
    PlaybackProxy? proxy,
  ) {
    final isLocalFile =
        source.sourceIdentity?.startsWith(kLocalIdentityPrefix) == true;
    final alreadyProxied =
        proxy != null && source.url.startsWith(proxy.baseUrl);
    final useProxy = (!alreadyProxied && canProxyUrl(source.url))
        ? proxy
        : null;

    String streamUrl;
    if (source.isFileSource && proxy != null) {
      streamUrl =
          proxy.fileSourceUrl(
            mediaKey(item),
            fileSourceId: source.fileSourceId!,
            path: source.filePath!,
            startMs: source.startMs,
            endMs: source.endMs,
          ) ??
          source.url;
    } else if (isLocalFile && proxy != null) {
      streamUrl =
          proxy.localFileUrl(source.url) ??
          (canProxyUrl(source.url)
              ? proxy.streamUrl(mediaKey(item), source.url, source.headers)
              : source.url);
    } else if (useProxy == null) {
      streamUrl = source.url;
    } else {
      final keySource = _resolver.sourceByIdentity(item, source.sourceIdentity);
      streamUrl = useProxy.streamUrl(
        mediaKey(item, null, keySource, source.quality),
        source.url,
        source.headers,
      );
    }

    final coverUri = isRemoteHttpUrl(item.artwork)
        ? Uri.tryParse(cachedArtworkUrl(item.artwork))
        : null;
    final start = source.startMs > 0
        ? Duration(milliseconds: source.startMs)
        : null;
    final end = source.endMs != null
        ? Duration(milliseconds: source.endMs!)
        : null;
    return PlaybackMedia(
      id: item.identity.isNotEmpty ? item.identity : source.url,
      url: streamUrl,
      title: item.title.isEmpty ? '未知歌曲' : item.title,
      artist: item.artist,
      album: item.album,
      artUri: coverUri,
      duration: item.duration,
      headers: (useProxy == null && !isLocalFile) ? source.headers : null,
      start: start,
      end: end,
    );
  }

  /// 构造局域网投送用的媒体请求（DLNA 渲染器拉流）。
  ///
  /// 与本地播放同样三选一，只是地址换成局域网前缀：本地归档 → 文件源 →
  /// 代理曲目。调用前需先 `proxy.enableLan()`。所有地址都由音乐信息直接
  /// 生成，不依赖内存登记表。
  ///
  /// 局域网投送必须经过本地代理（渲染器需要 HTTP 源），代理不可用或曲目
  /// 没有任何可代理来源时返回 null（调用方负责提示并清理 LAN 监听）。
  PlaybackMedia? buildLanMedia(
    Track item, {
    required PlaybackProxy? proxy,
    required String quality,
  }) {
    if (proxy == null) return null;
    final key = mediaKey(item);
    String? streamUrl;

    final localUrl = localSourceUrl(item, proxy);
    if (localUrl != null) {
      final local = item.sourceOfPlugin(kLocalPluginId);
      if (local != null) {
        streamUrl = proxy.lanLocalFileUrl(local.id);
      }
    }
    if (streamUrl == null) {
      final fileSource = fileSourceResolved(item, proxy);
      if (fileSource != null) {
        streamUrl = proxy.lanFileSourceUrl(key, item: item);
      }
    }
    if (streamUrl == null && canProxyTrack(item)) {
      proxy.registerTrack(key, item: item, quality: quality);
      streamUrl = proxy.lanStreamUrl(key, item: item, quality: quality);
    }
    if (streamUrl == null) return null;

    final coverUrl = isRemoteHttpUrl(item.artwork)
        ? proxy.lanCoverUrl(item.artwork)
        : null;
    final duration = _durationFor(item, proxy);
    return PlaybackMedia(
      id: item.identity.isNotEmpty ? item.identity : streamUrl,
      url: streamUrl,
      title: item.title.isEmpty ? '未知歌曲' : item.title,
      artist: item.artist,
      album: item.album,
      artUri: coverUrl == null ? null : Uri.tryParse(coverUrl),
      duration: duration,
    );
  }

  /// 曲目时长：优先条目声明，其次代理缓存的容器时长。
  Duration? _durationFor(Track item, PlaybackProxy? proxy) {
    final declared = item.duration;
    if (declared != null && declared > Duration.zero) return declared;
    return proxy?.cachedDuration(mediaKey(item));
  }
}

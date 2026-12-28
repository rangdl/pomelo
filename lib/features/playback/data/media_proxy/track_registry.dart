part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension TrackRegistryExt on MediaProxyServer {
  void _listen(HttpServer server) {
    server.listen(
      _handle,
      onError: (Object error) => AppLogger.instance.error(
        LogModule.proxy,
        '媒体服务异常',
        fields: {'kind': describeError(error)},
        exception: error,
      ),
    );
  }

  /// 开启局域网监听（DLNA 投送用），返回局域网地址前缀。
  ///
  /// 与 loopback 监听共用同一份 secret，但绑定独立的随机端口
  /// （同端口再绑 anyIPv4 在部分平台会因端口占用失败）：渲染器拿到的
  /// `lanStreamUrl` 指向本机局域网 IP，仍必须带上随机口令才能取流。
  /// 已有监听时直接复用；找不到可用局域网地址或绑定失败时返回 null
  /// （调用方应提示用户）。
  Future<String?> enableLan() async {
    final existing = lanBaseUrl;
    if (existing != null) return existing;
    final ip = await MediaProxyServer.pickLanIpv4();
    if (ip == null) {
      AppLogger.instance.warn(LogModule.proxy, '开启局域网监听失败：没有可用的局域网 IPv4 地址');
      return null;
    }
    try {
      final server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
      server.idleTimeout = const Duration(seconds: 5);
      _lanServer = server;
      _lanAddress = ip;
      _listen(server);
      AppLogger.instance.info(
        LogModule.proxy,
        '媒体服务已开启局域网监听',
        fields: {'port': '${server.port}', 'address': ip},
      );
      return lanBaseUrl;
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.proxy,
        '开启局域网监听失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }

  /// 关闭局域网监听（停止 DLNA 投送后调用）。
  Future<void> disableLan() async {
    final server = _lanServer;
    _lanServer = null;
    _lanAddress = null;
    if (server == null) return;
    try {
      await server.close(force: true);
    } catch (_) {
      // 关闭失败不影响本地播放。
    }
    AppLogger.instance.info(LogModule.proxy, '媒体服务已关闭局域网监听');
  }

  /// 生成局域网播放地址；需先调用 [enableLan]。
  ///
  /// 路径与参数与本地播放地址完全一致，只把 host 换成局域网前缀。
  /// 曲目信息优先用调用方传入的 [item]，未传时退回运行期上下文。
  String? lanStreamUrl(
    String cacheKey, {
    Track? item,
    String? quality,
    bool auto = false,
  }) {
    final context = _tracks[cacheKey];
    final resolved = item ?? context?.item;
    if (resolved == null) return null;
    return _lanMediaUrl(
      _trackParams(
        cacheKey,
        item: resolved,
        quality: quality ?? context?.quality ?? 'standard',
        auto: auto,
      ),
    );
  }

  /// 生成本地音乐库归档文件的局域网地址；需先调用 [enableLan]。
  String? lanLocalFileUrl(String path) {
    if (path.isEmpty) return null;
    return _lanMediaUrl({'type': 'local', 'path': path});
  }

  /// 生成文件源来源的局域网地址；需先调用 [enableLan]。
  String? lanFileSourceUrl(String cacheKey, {Track? item}) {
    final resolved = item ?? _tracks[cacheKey]?.item;
    if (resolved == null) return null;
    // 与 SourcePlanner.fileSourceResolved 保持同一选择规则：按 priority 排序。
    final sources =
        resolved.trackSources
            .where((s) => s.isFileSource && s.pluginId != kLocalPluginId)
            .toList()
          ..sort((a, b) => a.priority.compareTo(b.priority));
    final source = sources.firstOrNull;
    final fileSourceId = source?.fileSourceId;
    final path = source?.filePath ?? '';
    if (source == null || fileSourceId == null || path.isEmpty) return null;
    return _lanMediaUrl({
      'type': 'filesrc',
      'k': cacheKey,
      'src': '$fileSourceId',
      'path': path,
      if (source.startMs > 0) 'start': '${source.startMs}',
      if (source.endMs != null) 'end': '${source.endMs}',
    });
  }

  /// 生成封面的局域网地址；需先调用 [enableLan]。
  String? lanCoverUrl(String remoteUrl) {
    if (remoteUrl.isEmpty) return null;
    return _lanMediaUrl({'type': 'cover', 'url': remoteUrl});
  }
}

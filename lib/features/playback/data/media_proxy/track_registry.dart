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
  /// 与 loopback 监听共用同一份登记表与 secret，但绑定独立的随机端口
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

  /// 为已登记的曲目生成局域网地址；需先调用 [enableLan]。
  ///
  /// 与 [registerTrack] 使用同一个 token，因此局域网设备请求的路径与
  /// 本地播放完全一致，走同一套缓存 / 取链 / Range 逻辑。
  String? lanStreamUrl(String cacheKey) {
    final base = lanBaseUrl;
    if (base == null) return null;
    final token = _hash(cacheKey);
    return '$base/$_secret/stream/$token';
  }

  /// 为本地音乐库归档文件生成局域网地址；需先调用 [enableLan]。
  String? lanLocalFileUrl(String path) {
    final base = lanBaseUrl;
    if (base == null || path.isEmpty) return null;
    final token = _hash('localfile:$path');
    return '$base/$_secret/local/$token';
  }

  /// 为文件源登记生成局域网地址；需先调用 [enableLan]。
  String? lanFileSourceUrl(String cacheKey) {
    final base = lanBaseUrl;
    if (base == null) return null;
    final token = _hash('filesrc:$cacheKey');
    return '$base/$_secret/filesrc/$token';
  }

  /// 为封面登记生成局域网地址；需先调用 [enableLan]。
  ///
  /// 与 [coverUrl] 共用同一份登记表与缓存文件：先登记条目，再返回局域网
  /// 前缀下的同一 token 地址，供 DLNA 渲染器拉取 `albumArtURI`。
  String? lanCoverUrl(String remoteUrl) {
    final base = lanBaseUrl;
    if (base == null || remoteUrl.isEmpty) return null;
    coverUrl(remoteUrl);
    final token = _hash('cover:$remoteUrl');
    return '$base/$_secret/cover/$token';
  }
}

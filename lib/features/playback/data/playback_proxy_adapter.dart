import '../../../shared/models/track.dart';
import '../domain/playback_ports.dart';
import 'media_proxy_server.dart';

/// 把 [MediaProxyServer] 适配成编排层依赖的 [PlaybackProxy] 端口。
class MediaProxyAdapter implements PlaybackProxy {
  MediaProxyAdapter(this._server);

  final MediaProxyServer _server;

  @override
  String get baseUrl => _server.baseUrl;

  @override
  String registerTrack(
    String cacheKey, {
    required Track item,
    required String quality,
    bool auto = false,
  }) =>
      _server.registerTrack(cacheKey, item: item, quality: quality, auto: auto);

  @override
  String? localFileUrl(String path) => _server.localFileUrl(path);

  @override
  String? fileSourceUrl(
    String cacheKey, {
    required int fileSourceId,
    required String path,
    int startMs = 0,
    int? endMs,
  }) => _server.fileSourceUrl(
    cacheKey,
    fileSourceId: fileSourceId,
    path: path,
    startMs: startMs,
    endMs: endMs,
  );

  @override
  String streamUrl(
    String cacheKey,
    String remoteUrl,
    Map<String, String>? headers,
  ) => _server.streamUrl(cacheKey, remoteUrl, headers);

  @override
  Future<void> prefetchAudio(String cacheKey) =>
      _server.prefetchAudio(cacheKey);

  @override
  Future<void> prefetchCover(String remoteUrl) =>
      _server.prefetchCover(remoteUrl);

  @override
  Future<void> evictAudio(String cacheKey) => _server.evictAudio(cacheKey);

  @override
  Future<String?> enableLan() => _server.enableLan();

  @override
  Future<void> disableLan() => _server.disableLan();

  @override
  String? get lanBaseUrl => _server.lanBaseUrl;

  @override
  bool get lanListening => _server.lanListening;

  @override
  String? lanStreamUrl(
    String cacheKey, {
    Track? item,
    String? quality,
    bool auto = false,
  }) =>
      _server.lanStreamUrl(cacheKey, item: item, quality: quality, auto: auto);

  @override
  String? lanLocalFileUrl(String path) => _server.lanLocalFileUrl(path);

  @override
  String? lanFileSourceUrl(String cacheKey, {Track? item}) =>
      _server.lanFileSourceUrl(cacheKey, item: item);

  @override
  String? lanCoverUrl(String remoteUrl) => _server.lanCoverUrl(remoteUrl);

  @override
  Duration? cachedDuration(String cacheKey) => _server.cachedDuration(cacheKey);
}

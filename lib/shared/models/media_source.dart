/// 可播放地址。宿主只消费 url 与 headers，
/// 插件返回的其他字段不进入模型。
class MediaSource {
  const MediaSource({
    required this.url,
    this.headers = const <String, String>{},
    this.quality,
    this.expiresAt,
  });

  /// 播放地址。
  final String url;

  /// 随请求携带的请求头（部分平台防盗链需要 Referer / UA）。
  final Map<String, String> headers;

  /// 插件实际提供的音质标识，可能为空。
  final String? quality;

  /// 播放地址过期时间（Unix 毫秒）。为空表示不过期。
  ///
  /// 媒体服务器插件返回的直链/转码流地址通常带签名有效期，宿主在缓存命中时
  /// 据此判断是否需要重新取链。
  final int? expiresAt;

  /// 在 [nowMs]（默认当前时间）时是否已过期。
  bool isExpired([int? nowMs]) {
    final expires = expiresAt;
    if (expires == null) return false;
    return (nowMs ?? DateTime.now().millisecondsSinceEpoch) >= expires;
  }
}

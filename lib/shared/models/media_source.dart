/// 可播放地址。宿主只消费 url 与 headers，
/// 插件返回的其他字段不进入模型。
class MediaSource {
  const MediaSource({
    required this.url,
    this.headers = const <String, String>{},
    this.quality,
  });

  /// 播放地址。
  final String url;

  /// 随请求携带的请求头（部分平台防盗链需要 Referer / UA）。
  final Map<String, String> headers;

  /// 插件实际提供的音质标识，可能为空。
  final String? quality;
}

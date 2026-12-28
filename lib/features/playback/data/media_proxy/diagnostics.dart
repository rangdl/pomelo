part of '../media_proxy_server.dart';

// ignore_for_file: invalid_use_of_protected_member
extension DiagnosticsExt on MediaProxyServer {
  /// 取 URL 的主机名，失败时原样返回，日志里至少要能看出打到哪个域。
  String _hostOf(String url) {
    final uri = Uri.tryParse(url);
    return uri?.host.isNotEmpty == true ? uri!.host : url;
  }

  /// URL 太长会把日志行撑得很宽，截断保留能定位的部分。
  String _short(String url, {int max = 120}) =>
      url.length <= max ? url : '${url.substring(0, max)}…';

  /// 把异常归类成一句可读的原因，便于在日志里快速判断方向。
  String _describeError(Object error) {
    final text = error.toString();
    if (text.contains('CERTIFICATE_VERIFY_FAILED') ||
        text.contains('HandshakeException')) {
      return 'TLS证书校验失败';
    }
    if (error is TimeoutException) return '读取超时';
    if (error is SocketException) return '连接失败';
    if (text.contains('HttpException')) return 'HTTP协议错误';
    if (error is FormatException) return '地址格式错误';
    return error.runtimeType.toString();
  }

  /// 新建 HttpClient。
  ///
  /// 默认严格校验证书。用户可在设置里选择放宽（`allowInvalidCertificate`）：
  /// 部分音源 CDN 证书与域名不匹配，不放宽会表现为封面全空、个别音源播不了。
  /// 这是安全取舍，所以做成开关而不是宿主写死，并在设置页写清代价。
  HttpClient _newHttpClient({int timeoutSeconds = 15}) {
    final client = HttpClient()
      ..connectionTimeout = Duration(seconds: timeoutSeconds)
      ..idleTimeout = const Duration(seconds: 15);
    if (allowInvalidCertificate) {
      client.badCertificateCallback = (cert, host, port) {
        AppLogger.instance.warn(
          LogModule.proxy,
          '已放行证书异常的连接',
          fields: {'host': host, 'port': '$port', 'subject': cert.subject},
        );
        return true;
      };
    }
    return client;
  }
}

/// DLNA / UPnP AV 协议错误类型。
///
/// 把 SOAP Fault 里的 UPnPError、传输层超时、设备离线、HTTP 失败等
/// 统一收拢成一种可携带错误码的异常，方便编排层决定是否重试或降级。
library;

/// UPnP 标准错误码。
///
/// 只收录 AVTransport / RenderingControl / 通用 UPnP 里常见且语义明确的码，
/// 其余码值仍会保留在 [DlnaUpnpException.upnpCode] 中，不会被丢弃。
class DlnaUpnpErrorCode {
  DlnaUpnpErrorCode._();

  /// 通用：非法动作。
  static const int invalidAction = 401;

  /// 通用：非法参数。
  static const int invalidArgs = 402;

  /// 通用：动作失败。
  static const int actionFailed = 501;

  /// 通用：缺少必需动作。
  static const int actionNotImplemented = 602;

  /// AVTransport：转换不被允许（当前状态下不能执行该动作）。
  static const int transitionNotAvailable = 701;

  /// AVTransport：没有可用的内容。
  static const int noContents = 702;

  /// AVTransport：读取错误。
  static const int readError = 704;

  /// AVTransport：不支持播放该格式。
  static const int playFormatNotSupported = 714;

  /// AVTransport：不支持 Seek 的目标模式。
  static const int seekModeNotSupported = 710;

  /// AVTransport：非法 Seek 目标。
  static const int illegalSeekTarget = 711;

  /// AVTransport：播放速度无效。
  static const int playSpeedNotSupported = 717;

  /// RenderingControl：音量无效（超出设备范围）。
  static const int invalidVolume = 601;

  /// 通用：资源不可用。
  static const int resourceUnavailable = 716;

  /// 通用：受保护内容。
  static const int restrictedObject = 718;

  /// 通用：未授权。
  static const int unauthorized = 606;

  /// 把错误码映射为面向用户的中文说明。
  static String describe(int code) {
    switch (code) {
      case invalidAction:
        return '设备不支持该控制动作（401）';
      case invalidArgs:
        return '控制参数无效（402）';
      case actionFailed:
        return '设备执行动作失败（501）';
      case invalidVolume:
        return '音量超出设备支持范围（601）';
      case actionNotImplemented:
        return '设备未实现该动作（602）';
      case unauthorized:
        return '设备拒绝授权（606）';
      case transitionNotAvailable:
        return '当前状态下无法切换播放（701）';
      case noContents:
        return '设备没有可播放内容（702）';
      case readError:
        return '设备读取媒体失败（704）';
      case seekModeNotSupported:
        return '设备不支持该定位模式（710）';
      case illegalSeekTarget:
        return '定位目标非法（711）';
      case playFormatNotSupported:
        return '设备不支持该音频格式（714）';
      case resourceUnavailable:
        return '设备资源不可用（716）';
      case playSpeedNotSupported:
        return '设备不支持该播放速度（717）';
      case restrictedObject:
        return '内容受设备保护限制（718）';
      default:
        return '设备返回未知错误（$code）';
    }
  }
}

/// DLNA 操作异常基类。
sealed class DlnaException implements Exception {
  const DlnaException(this.message);

  /// 面向用户的简体中文说明。
  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// 设备返回了 UPnPError（SOAP Fault）。
class DlnaUpnpException extends DlnaException {
  const DlnaUpnpException(this.code, {String? detail, this.description})
    : super(detail ?? '');

  /// UPnPError 的 errorCode。
  final int code;

  /// errorDescription 原文（设备可能返回英文）。
  final String? description;

  /// 面向用户的中文描述。
  String get userMessage =>
      description != null && description!.isNotEmpty && code == 0
      ? description!
      : DlnaUpnpErrorCode.describe(code);

  @override
  String toString() {
    final desc = description == null ? '' : ' / $description';
    return 'DlnaUpnpException($code$desc): $userMessage';
  }
}

/// 请求超时。
class DlnaTimeoutException extends DlnaException {
  const DlnaTimeoutException([super.message = '设备响应超时']);
}

/// 设备离线（连接被拒绝、不可达或描述过期）。
class DlnaDeviceOfflineException extends DlnaException {
  const DlnaDeviceOfflineException([super.message = 'DLNA 设备已离线']);
}

/// HTTP 请求失败（非 2xx 响应）。
class DlnaHttpException extends DlnaException {
  const DlnaHttpException(this.statusCode, [String? reason, this.uri])
    : super(reason ?? 'HTTP 请求失败（$statusCode）');

  final int statusCode;
  final Uri? uri;

  @override
  String toString() =>
      'DlnaHttpException($statusCode${uri == null ? '' : ', $uri'}): $message';
}

/// 协议内容解析失败（XML 畸形、字段缺失、SCPD 非法等）。
class DlnaParseException extends DlnaException {
  const DlnaParseException(super.message);
}

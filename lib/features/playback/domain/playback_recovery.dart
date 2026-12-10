/// 播放失败的分类与自愈预算。
///
/// 现状问题：所有失败一视同仁，固定 5 秒后跳下一首。但失败的成因差别很大——
/// 断网时跳十首也没用（全都会失败，还会触发代理的连续失败熔断把播放停掉），
/// 而鉴权失效更不该自动重试（换一百次也不会替用户登录）。
///
/// 这里只做纯判断，不碰计时器、不碰网络，便于单测。真正的调度在
/// `player_actions.dart`。
library;

/// 播放失败的类型。决定「要不要自愈」与「怎么提示」。
enum PlaybackFailureKind {
  /// 没有网络。等网络恢复事件再续播，不消耗重试次数。
  networkUnavailable,

  /// 取链/加载的瞬时失败。静默自愈，退避重试同一首。
  transientResolution,

  /// 需要登录或凭证过期。保留常驻错误提示，不自动重试。
  authRequired,

  /// 付费/版权受限。保留提示，不自动重试。
  paidContent,

  /// 插件不支持。保留提示，不自动重试。
  unsupported,

  /// 用户主动取消（切歌、暂停）。什么都不做。
  userCanceled,

  /// 无法归类。按瞬时失败处理，但只自愈有限次。
  unknown;

  /// 是否值得静默自愈（不打断用户、不弹常驻错误）。
  bool get autoRecoverable =>
      this == networkUnavailable ||
      this == transientResolution ||
      this == unknown;

  /// 是否应该保留常驻错误提示。
  bool get needsPersistentNotice => !autoRecoverable && this != userCanceled;

  /// 自愈是否消耗重试预算。
  ///
  /// 断网不消耗：网一恢复就能播，不应该因为「等了两小时」把次数用光。
  bool get consumesBudget => this == transientResolution || this == unknown;
}

/// 把插件错误码归一成失败类型。
///
/// 错误码来自 `PluginCallException.code`（插件自己抛的）与宿主包装的错误。
/// 认不出来的一律按 [PlaybackFailureKind.transientResolution]：宁可多试一次，
/// 也不要因为归类失败就直接跳过一首本来能放的歌。
PlaybackFailureKind classifyPlaybackFailure({
  Object? error,
  required bool hasNetwork,
}) {
  if (!hasNetwork) return PlaybackFailureKind.networkUnavailable;
  final code = _codeOf(error);
  switch (code) {
    case 'AUTH_REQUIRED':
    case 'AUTH_EXPIRED':
    case 'NEED_LOGIN':
      return PlaybackFailureKind.authRequired;
    case 'PAID':
    case 'VIP_REQUIRED':
    case 'COPYRIGHT':
      return PlaybackFailureKind.paidContent;
    case 'UNSUPPORTED':
    case 'INVALID_SETTINGS':
      return PlaybackFailureKind.unsupported;
    case 'USER_CANCELED':
    case 'CANCELED':
      return PlaybackFailureKind.userCanceled;
  }
  final text = (error?.toString() ?? '').toLowerCase();
  if (text.contains('socketexception') ||
      text.contains('failed host lookup') ||
      text.contains('network is unreachable') ||
      text.contains('connection refused') ||
      text.contains('connection reset') ||
      text.contains('timed out') ||
      text.contains('timeoutexception')) {
    return PlaybackFailureKind.transientResolution;
  }
  if (text.contains('auth') || text.contains('登录') || text.contains('未登录')) {
    return PlaybackFailureKind.authRequired;
  }
  return PlaybackFailureKind.transientResolution;
}

/// 从异常对象里取插件错误码；没有时返回空串。
String _codeOf(Object? error) {
  // 避免 import 插件运行时（domain 不该依赖 data/runtime）：
  // 只读它公开的 `code` 字段，用动态访问兜住。
  try {
    final dynamic value = error;
    final code = value.code;
    return code is String ? code.toUpperCase() : '';
  } catch (_) {
    return '';
  }
}

/// 自愈预算：前台与后台两档退避。
///
/// 前台 1/2/4/8s：用户在看屏幕，等太久会以为卡死。
/// 后台 30/60/120s：没人看屏幕，频繁重试只会耗电与打爆音源接口。
///
/// 用**尝试次数**而不是「已等待多久」来推进：这样切前台/后台时不会因为
/// 时间基准变化而突然跳级。
class PlaybackRecoveryBudget {
  PlaybackRecoveryBudget({
    this.foregroundDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
    ],
    this.backgroundDelays = const [
      Duration(seconds: 30),
      Duration(seconds: 60),
      Duration(seconds: 120),
    ],
  });

  final List<Duration> foregroundDelays;
  final List<Duration> backgroundDelays;

  int _attempts = 0;

  /// 已消耗的尝试次数。
  int get attempts => _attempts;

  /// 预算是否已用尽（前台档用完即算尽）。
  bool get exhausted => _attempts >= foregroundDelays.length;

  /// 下一次重试前要等多久；预算用尽时返回 null。
  ///
  /// [foreground] 为 false 时用后台档（按同一个尝试次数取值，
  /// 超出后台表长度就取最后一档，不额外放大）。
  Duration? nextDelay({required bool foreground}) {
    if (exhausted) return null;
    final table = foreground ? foregroundDelays : backgroundDelays;
    if (table.isEmpty) return null;
    final index = _attempts < table.length ? _attempts : table.length - 1;
    return table[index];
  }

  /// 记录一次尝试。只有 [consumesBudget] 的失败才应该调用它。
  void consume() => _attempts++;

  /// 播放成功或换歌后复位。
  void reset() => _attempts = 0;
}

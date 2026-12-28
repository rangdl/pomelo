import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track.dart';
import '../../../shared/network/network_status.dart';
import '../../../shared/widgets/top_toast.dart';
import '../domain/playback_ports.dart';
import '../domain/playback_recovery.dart';
import '../presentation/playback_providers.dart';

/// 播放失败恢复：自愈退避、断网等待、预算用尽跳歌与失败提示。
///
/// 只处理播放自身的失败恢复；取链成败计数完全在代理层，不在这里。
/// 对播放引擎的操作统一走 [PlaybackHost] 端口（本地引擎或远端目标适配器）。
class FailureRecoveryController {
  FailureRecoveryController({
    required this.ref,
    required this.host,
    required this.trackFields,
    required this.safePlay,
    required this.skip,
  });

  final Ref ref;
  final PlaybackHost host;
  final Map<String, String> Function(Track? item) trackFields;
  final Future<void> Function(Track item, {bool auto}) safePlay;
  final Future<void> Function({required bool next, bool auto}) skip;

  /// 播放失败后延迟多久才自动跳下一首（自愈预算用尽后）。
  static const Duration failSkipDelay = Duration(seconds: 5);

  Timer? _skipAfterFailureTimer;
  Timer? _recoveryTimer;
  Object? _recoveryToken;
  final PlaybackRecoveryBudget _recoveryBudget = PlaybackRecoveryBudget();
  String? _networkWaitTrackId;
  ProviderSubscription<AsyncValue<void>>? _networkRecoverySub;

  /// 真的开始播放了：清掉自愈状态与失败跳歌定时器。
  void onPlaybackSucceeded() {
    _skipAfterFailureTimer?.cancel();
    _skipAfterFailureTimer = null;
    cancelRecovery();
    _networkWaitTrackId = null;
  }

  /// 取消进行中的自愈（切歌、成功播放、用户主动暂停时调用）。
  void cancelRecovery() {
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _recoveryToken = null;
    _recoveryBudget.reset();
  }

  /// 代理报「连续取链失败已达上限」后停止播放。
  void onResolveFailuresExhausted(int limit) {
    _skipAfterFailureTimer?.cancel();
    unawaited(host.pause());
    _toast('连续 $limit 首取链失败，已停止播放', isError: true);
    AppLogger.instance.error(
      LogModule.playback,
      '连续取链失败达到上限，停止播放',
      fields: {'limit': '$limit'},
    );
  }

  /// 本次播放确定失败：回滚乐观播放态，并在控件上展示失败文案。
  void markPlaybackFailed() {
    // 回滚图标 + 停掉引擎。
    //
    // 只回滚图标不够：切歌时引擎里可能还留着上一首（新曲没加载成功），
    // 不停就会「按钮显示暂停、耳机里还在放上一首」。
    ref.read(playbackIntentProvider.notifier).clear();
    ref.read(playbackStageProvider.notifier).set(PlaybackStage.failed);
    unawaited(host.stop());
  }

  /// 确定的播放失败：open 抛异常、取链彻底失败、流提前截断等。
  ///
  /// **只处理确定失败**。mpv 的 error 日志流不参与判定——它把大量可恢复的
  /// 瞬时错误（首次 open 的 "Failed to open"、分片重试、上一遍播完的残留）
  /// 都按 error 报上来，据此停引擎会误伤正常播放。
  ///
  /// 失败按类型分流（见 [PlaybackFailureKind]）：
  /// - 断网：不跳歌、不消耗预算，等网络恢复事件再续播；
  /// - 瞬时失败：静默退避自愈（前台 1/2/4/8s，后台 30/60/120s）；
  /// - 鉴权/付费/不支持：保留常驻提示，**不**自动重试（换一百次也没用）；
  /// - 预算用尽：回到原来的「5 秒后跳下一首」。
  void reportPlayFailure(
    Track item,
    String message, {
    bool auto = false,
    Object? error,
  }) {
    markPlaybackFailed();
    // 取链失败计数完全在代理层完成（代理拿到链接并拿到上游可读数据流
    // 即视为取链成功），播放器不参与、不上报。这里只负责播放自身的
    // 自愈/提示逻辑。

    final online = ref.read(networkStatusProvider).online;
    final kind = classifyPlaybackFailure(
      error: error ?? message,
      hasNetwork: online,
    );

    // 用户自己切走了：什么都不做（旧定时器也要清掉，别把新播放跳了）。
    if (kind == PlaybackFailureKind.userCanceled) {
      cancelRecovery();
      return;
    }

    // 断网：不跳歌、不消耗预算，等网络恢复再续播同一首。
    if (kind == PlaybackFailureKind.networkUnavailable) {
      _awaitNetworkAndRetry(item);
      return;
    }

    // 鉴权 / 付费 / 不支持：保留常驻提示，不自动重试。
    if (kind.needsPersistentNotice) {
      cancelRecovery();
      AppLogger.instance.error(
        LogModule.playback,
        '播放失败（不可自愈）',
        fields: {
          ...trackFields(item),
          'plugin': item.pluginId ?? '未知',
          'kind': kind.name,
          'reason': elide(message, max: 160),
        },
        exception: error,
      );
      _toast(_failureHint(kind, message), isError: true);
      return;
    }

    // 瞬时失败：先退避自愈同一首，预算用尽后才跳下一首。
    if (_recoveryBudget.exhausted) {
      _fallThroughToSkip(item, message, kind: kind);
      return;
    }

    if (kind.consumesBudget) _recoveryBudget.consume();
    final foreground = ref.read(playbackForegroundProvider);
    final delay = _recoveryBudget.nextDelay(foreground: foreground);
    if (delay == null) {
      _fallThroughToSkip(item, message, kind: kind);
      return;
    }

    final token = Object();
    _recoveryToken = token;
    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(delay, () {
      if (!identical(_recoveryToken, token)) return;
      _recoveryToken = null;
      // 用户已经切歌或暂停：不再续播旧曲。
      if (ref.read(nowPlayingProvider)?.identity != item.identity) return;
      if (host.userPaused) return;
      AppLogger.instance.info(
        LogModule.playback,
        '失败自愈：重试同一首',
        fields: {
          ...trackFields(item),
          'kind': kind.name,
          'attempt': '${_recoveryBudget.attempts}',
          'delayMs': '${delay.inMilliseconds}',
          'foreground': '$foreground',
        },
      );
      unawaited(safePlay(item, auto: auto));
    });

    AppLogger.instance.warn(
      LogModule.playback,
      '播放失败，进入自愈退避',
      fields: {
        ...trackFields(item),
        'plugin': item.pluginId ?? '未知',
        'kind': kind.name,
        'reason': elide(message, max: 160),
        'retryAfterMs': '${delay.inMilliseconds}',
        'attempt': '${_recoveryBudget.attempts}',
      },
    );
  }

  /// 预算用尽或不可自愈：回到「提示 + 延迟跳下一首」。
  void _fallThroughToSkip(
    Track item,
    String message, {
    required PlaybackFailureKind kind,
  }) {
    cancelRecovery();
    AppLogger.instance.error(
      LogModule.playback,
      '播放失败，稍后自动跳下一首',
      fields: {
        ...trackFields(item),
        'plugin': item.pluginId ?? '未知',
        'kind': kind.name,
        'reason': elide(message, max: 160),
        'retryAfter': '${failSkipDelay.inSeconds}s',
      },
    );
    _toast('播放失败: $message，${failSkipDelay.inSeconds} 秒后跳下一首', isError: true);
    final items = ref.read(playQueueProvider);
    if (items.length <= 1) return;
    _skipAfterFailureTimer?.cancel();
    _skipAfterFailureTimer = Timer(failSkipDelay, () {
      final current = ref.read(nowPlayingProvider);
      if (current?.identity != item.identity) return;
      if (host.userPaused) return;
      skip(next: true, auto: true);
    });
  }

  /// 断网：只提示一次，等网络恢复事件再续播同一首。
  ///
  /// 不用定时器轮询：`connectivity_plus` 的恢复事件比任何轮询都及时，
  /// 且断网期间不该消耗任何预算。
  void _awaitNetworkAndRetry(Track item) {
    cancelRecovery();
    _networkWaitTrackId = item.identity;
    _toast('网络已断开，恢复后自动继续播放', isError: true);
    AppLogger.instance.warn(
      LogModule.playback,
      '断网导致播放失败，等待网络恢复',
      fields: {...trackFields(item)},
    );
    // 订阅只建一次；恢复时的续播由 [_onNetworkRecovered] 处理。
    _networkRecoverySub ??= ref.listen(networkRecoveredProvider, (
      previous,
      next,
    ) {
      if (!next.hasValue) return;
      _onNetworkRecovered();
    });
  }

  /// 网络恢复：若确实在等待且用户没切走，续播同一首。
  void _onNetworkRecovered() {
    final waitingId = _networkWaitTrackId;
    if (waitingId == null) return;
    _networkWaitTrackId = null;
    final current = ref.read(nowPlayingProvider);
    if (current == null || current.identity != waitingId) return;
    if (host.userPaused) return;
    AppLogger.instance.info(
      LogModule.playback,
      '网络恢复，续播',
      fields: {...trackFields(current)},
    );
    unawaited(safePlay(current, auto: true));
  }

  /// 不可自愈失败的用户可读提示。
  static String _failureHint(PlaybackFailureKind kind, String message) {
    return switch (kind) {
      PlaybackFailureKind.authRequired => '需要登录或登录已过期，请到插件设置里重新登录',
      PlaybackFailureKind.paidContent => '这首歌需要付费或会员，无法播放',
      PlaybackFailureKind.unsupported => '当前插件不支持播放这首歌',
      _ => '播放失败: $message',
    };
  }

  void _toast(String message, {bool isError = false}) {
    try {
      if (isError) {
        TopToast.error(message);
      } else {
        TopToast.info(message);
      }
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.playback,
        '提示浮层不可用，忽略本次提示',
        fields: {'message': message, 'kind': describeError(e)},
      );
    }
  }

  void dispose() {
    _skipAfterFailureTimer?.cancel();
    _recoveryTimer?.cancel();
    _networkRecoverySub?.close();
  }
}

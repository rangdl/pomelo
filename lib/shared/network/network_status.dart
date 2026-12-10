import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 网络可达性。
///
/// 只回答一个问题：「现在有没有网络」。断网时播放失败不该跳下一首——
/// 跳十首也会全失败，还会触发代理的连续失败熔断把播放整个停掉。
///
/// **注意语义**：`connectivity_plus` 报告的是「有没有网络接口」，
/// 不是「目标服务器可不可达」。连上 Wi-Fi 但没有外网时它仍报 online。
/// 所以这里只用于「断网时不要重试」，不用于「在线就一定成功」。
class NetworkStatus {
  const NetworkStatus({required this.online});

  final bool online;

  static const NetworkStatus onlineStatus = NetworkStatus(online: true);
  static const NetworkStatus offline = NetworkStatus(online: false);

  @override
  bool operator ==(Object other) =>
      other is NetworkStatus && other.online == online;

  @override
  int get hashCode => online.hashCode;
}

/// 当前网络状态。默认 online（未初始化时不要误判成断网）。
class NetworkStatusNotifier extends Notifier<NetworkStatus> {
  StreamSubscription<List<ConnectivityResult>>? _sub;

  @override
  NetworkStatus build() {
    final connectivity = Connectivity();
    // 首次查询：冷启动时可能本来就是断网状态。
    unawaited(
      connectivity
          .checkConnectivity()
          .then((result) {
            if (ref.mounted) state = _fromResult(result);
          })
          .catchError((Object _) {
            if (ref.mounted) state = NetworkStatus.onlineStatus;
          }),
    );
    _sub = connectivity.onConnectivityChanged.listen((result) {
      if (ref.mounted) state = _fromResult(result);
    }, onError: (_) {});
    ref.onDispose(() => _sub?.cancel());
    return NetworkStatus.onlineStatus;
  }

  static NetworkStatus _fromResult(List<ConnectivityResult> result) {
    // 空列表或只有 none 视为断网。
    final online = result.any((r) => r != ConnectivityResult.none);
    return NetworkStatus(online: online);
  }
}

final networkStatusProvider =
    NotifierProvider<NetworkStatusNotifier, NetworkStatus>(
      NetworkStatusNotifier.new,
    );

/// 网络从「断」变为「通」时的通知源。
///
/// 播放失败时若处于断网状态，不消耗重试预算、不跳下一首，而是等这个流
/// 发一次事件再续播。单独成 provider 是为了让测试能注入自己的流。
final networkRecoveredProvider = StreamProvider<void>((ref) {
  final controller = StreamController<void>.broadcast();
  ref.onDispose(controller.close);
  ref.listen(networkStatusProvider, (previous, next) {
    if (previous != null && !previous.online && next.online) {
      controller.add(null);
    }
  });
  return controller.stream;
});

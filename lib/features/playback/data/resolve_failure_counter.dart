/// 连续「取链失败」计数。
///
/// 取链（含兜底）整体在本地代理里完成，播放器拿到的永远是一条本地地址：
/// 它既不知道取链发生过，也不知道同一首失败了几次。计数因此归做过取链的
/// 地方（[MediaProxyServer]），播放器只消费结果。
class ResolveFailureCounter {
  /// 连续失败了多少首。
  int get failures => _failures;
  int _failures = 0;

  /// 自上次取链成功以来已计过失败的缓存键。
  ///
  /// 同一首歌的取链会被调用多次（播放前预解析、播放器请求、链接过期后
  /// 的重取），这些都只算「这一首失败了」一次，不能各数一次——否则一首
  /// 歌就能把上限打满。
  final Set<String> _counted = {};

  /// 记一次失败，返回当前连续失败数；同一首重复上报不重复计数。
  int failure(String cacheKey) {
    if (!_counted.add(cacheKey)) return _failures;
    return ++_failures;
  }

  /// 记一次成功：连续中断，计数清零。
  void success() {
    if (_failures == 0 && _counted.isEmpty) return;
    _failures = 0;
    _counted.clear();
  }

  /// 达到上限并已处理后清空，下一轮重新计。
  void reset() {
    _failures = 0;
    _counted.clear();
  }
}

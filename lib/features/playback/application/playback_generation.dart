/// 播放代次（generation）守卫。
///
/// 取链、打开都是异步的，且可能耗时数十秒（走完整条兜底链）。快速连点、
/// 自动切歌时，旧请求晚到会覆盖新曲目。每次发起播放 [start] 返回一个新代次；
/// 每次 await 之后用 [isStale] 比对，过期请求直接丢弃。
class PlaybackGeneration {
  int _current = 0;

  /// 当前代次（不新开一次播放）。用于给延迟任务绑定「我属于哪一轮」。
  int get current => _current;

  /// 开始一次新的播放，返回本次代次（之后可用 [isStale] 校验）。
  int start() => ++_current;

  /// 主动作废当前代次（如暂停未加载的曲目），使在途请求全部过期。
  void invalidate() => _current++;

  /// [token] 是否已过期（期间又发起了新播放/被作废）。
  bool isStale(int token) => token != _current;
}

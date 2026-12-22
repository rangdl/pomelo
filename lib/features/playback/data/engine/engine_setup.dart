part of '../audio_player_service.dart';

/// 创建底层 media_kit 播放器。
///
/// 均衡器探测与下发要靠读回 `af` 校验，而 mpv 的滤镜初始化失败只会打一条
/// warn 日志、不会抛异常。只订阅 error 级别时看不到这条线索，出问题只能靠
/// 猜。提到 warn 的代价是日志量略增，换来可诊断性。
///
/// [PlayerConfiguration.async] 必须关掉（默认 true）。
///
/// 开启时 media_kit 的 `_command` / `_setProperty` 走 `mpv_*_async`，然后
/// `await` 一个由 mpv 事件循环填充的 `Completer`——**没有超时**。而
/// `open` / `stop` / `play` / `seek` 全程持有 `NativePlayer.lock`（static，
/// 所有 Player 实例共用）。App 长时间在后台被系统冻结时事件投递中断，
/// 回执永远不来，锁就被永久占住：之后每一首歌的 open 都排在它后面，表现为
/// 「回到前台后一直在加载，切歌也放不出来」。关掉后这两处改走同步的
/// `mpv_command` / `mpv_set_property`，不再等回执，锁必然释放；事件循环
/// 停摆也不影响命令下发。
Player _createMpvPlayer() => Player(
  configuration: const PlayerConfiguration(
    logLevel: MPVLogLevel.warn,
    async: false,
  ),
);

extension EngineSetupExt on AudioPlayerService {
  /// 把 mpv 的 warn/error 日志转进应用日志，方便诊断滤镜类问题。
  ///
  /// 只转发与音频滤镜相关的行（均衡器、af、lavfi、filter），避免把 mpv
  /// 的其它噪声全部灌进日志文件。
  void _wireMpvDiagnostics() {
    _subs.add(
      _player.stream.log.listen((entry) {
        final text = entry.text.toLowerCase();
        if (!(text.contains('filter') ||
            text.contains('lavfi') ||
            text.contains('equalizer') ||
            text.contains('audio'))) {
          return;
        }
        AppLogger.instance.debug(
          LogModule.playback,
          'mpv ${entry.level}',
          fields: {'prefix': entry.prefix, 'text': elide(entry.text, max: 160)},
        );
      }),
    );
  }

  /// 放宽 mpv 的网络容忍度。
  ///
  /// 默认 `network-timeout` 只有 5 秒，直播式的音频流一旦某个分片慢了就被
  /// 判定为断开、整首歌回到失败态。音源 CDN 抖动、跨境线路慢都很常见，
  /// 这里调大：宁可多等几秒，也不要正在放的歌被打断。
  void _tuneNetwork() {
    final platform = _player.platform;
    // 只有原生后端（libmpv）有这些属性；Web 后端没有，直接跳过。
    if (platform is! NativePlayer) return;
    void apply(String key, String value) {
      // 平台未初始化完成时设置会失败，静默忽略即可：这些只是容错参数，
      // 拿不到也不会影响正常播放。
      platform.setProperty(key, value).catchError((Object e) {
        AppLogger.instance.debug(
          LogModule.playback,
          '设置 mpv 属性失败',
          fields: {'key': key, 'kind': describeError(e)},
        );
      });
    }

    // 网络读取超时（秒）：默认 5，改为 60，容忍慢速分片与跨境线路。
    apply('network-timeout', '60');
    // 读缓冲（秒）：缓冲 30 秒音频再开始播，网络抖动时不容易中断。
    apply('cache-secs', '30');
    // 允许向前/向后缓冲整个文件的后台读取，削峰。
    apply('demuxer-max-bytes', '32MiB');
    apply('demuxer-readahead-secs', '30');
    if (kDebugMode) {
      // 这些属性名写错时 mpv 会静默失败，读回来确认一次，免得「以为调大了」。
      for (final key in const ['network-timeout', 'cache-secs']) {
        platform
            .getProperty(key)
            .then(
              (v) => AppLogger.instance.debug(
                LogModule.playback,
                'mpv 属性已生效',
                fields: {'key': key, 'value': v},
              ),
              onError: (Object e) => AppLogger.instance.debug(
                LogModule.playback,
                '读取 mpv 属性失败',
                fields: {'key': key, 'kind': describeError(e)},
              ),
            );
      }
    }
  }
}

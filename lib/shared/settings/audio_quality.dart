/// 播放音质偏好。
///
/// 档位与 MusicFree 官方的 low/standard/high/super 对齐；到 LX 的
/// `musicUrl` 音质名则映射为 128k/320k/flac/flac24bit。
enum AudioQuality {
  low('低品'),
  standard('标准'),
  high('高品'),
  lossless('无损');

  const AudioQuality(this.label);

  final String label;

  /// 传给 MusicFree 插件 `getMediaSource(item, quality)` 的值。
  String get musicFreeValue => switch (this) {
    AudioQuality.low => 'low',
    AudioQuality.standard => 'standard',
    AudioQuality.high => 'high',
    AudioQuality.lossless => 'super',
  };

  /// 传给 PM 插件 `getMediaSource({ quality })` 的值。
  ///
  /// PM 规范使用 `128k/320k/flac/flac24bit` 这套档位名，与
  /// `sources[].qualities` 的声明保持一致；插件不需要再做 MusicFree 风格的映射。
  String get pmValue => switch (this) {
    AudioQuality.low => '128k',
    AudioQuality.standard => '320k',
    AudioQuality.high => 'flac',
    AudioQuality.lossless => 'flac24bit',
  };

  /// 传给 LX 脚本 `musicUrl` action 的 type 值（各脚本按此映射平台音质）。
  String get lxValue => switch (this) {
    AudioQuality.low => '128k',
    AudioQuality.standard => '320k',
    AudioQuality.high => 'flac',
    AudioQuality.lossless => 'flac24bit',
  };

  static AudioQuality fromName(String? name) => AudioQuality.values.firstWhere(
    (q) => q.name == name,
    orElse: () => AudioQuality.high,
  );

  /// 从代理/插件侧传回的档位写法还原（MusicFree 的 low/standard/high/super，
  /// 也兼容 PM/LX 的 128k/320k/flac/flac24bit）；无法识别时回退高品。
  static AudioQuality fromMusicFreeValue(String? value) {
    final text = (value ?? '').trim().toLowerCase();
    for (final q in AudioQuality.values) {
      if (q.musicFreeValue == text) return q;
    }
    return switch (text) {
      '128k' || '128' => AudioQuality.low,
      '320k' || '320' => AudioQuality.standard,
      'flac' => AudioQuality.high,
      'flac24bit' => AudioQuality.lossless,
      _ => AudioQuality.high,
    };
  }
}

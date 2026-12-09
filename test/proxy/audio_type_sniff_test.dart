import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/data/media_proxy_http_utils.dart';

/// 缓存音频的类型判定。
///
/// 真实类型只在上游响应头里，历史缓存没记过它。若一律回退 `audio/mpeg`，
/// 而缓存其实是 FLAC，播放器会按 MP3 解码，播一两秒报 `Error decoding audio`
/// ——线上日志里「单曲循环播到第二遍就停」就是这么来的。
void main() {
  group('sniffAudioType 按文件头识别', () {
    test('FLAC', () {
      expect(sniffAudioType('fLaC'.codeUnits + [0, 0, 0, 34]), 'audio/flac');
    });

    test('带 ID3 标签的 MP3', () {
      expect(sniffAudioType('ID3'.codeUnits + [4, 0, 0, 0]), 'audio/mpeg');
    });

    test('无 ID3、以帧同步开头的 MP3', () {
      expect(sniffAudioType([0xFF, 0xFB, 0x90, 0x64]), 'audio/mpeg');
    });

    test('Ogg / Opus', () {
      expect(sniffAudioType('OggS'.codeUnits + [0, 2, 0, 0]), 'audio/ogg');
    });

    test('MP4 / M4A（ftyp 在偏移 4）', () {
      expect(sniffAudioType([0, 0, 0, 32] + 'ftypM4A '.codeUnits), 'audio/mp4');
    });

    test('WAV', () {
      expect(
        sniffAudioType('RIFF'.codeUnits + [0, 0, 0, 0] + 'WAVE'.codeUnits),
        'audio/wav',
      );
    });

    test('识别不了返回 null（交给调用方回退）', () {
      expect(sniffAudioType([1, 2, 3, 4, 5, 6, 7, 8]), isNull);
      expect(sniffAudioType(const []), isNull);
      expect(sniffAudioType([0xFF]), isNull);
    });
  });

  test('guessAudioType 仍按扩展名兜底', () {
    expect(guessAudioType('https://x/a.flac'), 'audio/flac');
    expect(guessAudioType('https://x/a.m4a'), 'audio/mp4');
    expect(guessAudioType('https://x/a.ogg'), 'audio/ogg');
    // 无扩展名（插件常见）默认 MP3，此时靠嗅探纠正。
    expect(guessAudioType('https://x/stream?id=1'), 'audio/mpeg');
    expect(guessAudioType(''), 'audio/mpeg');
  });
}

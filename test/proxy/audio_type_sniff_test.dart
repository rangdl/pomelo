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

    test('ID3 开头不再直接判成 MP3（可能是套壳 FLAC）', () {
      // 至少 10 字节才能解析出标签长度。
      final head = [
        0x49, 0x44, 0x33, // "ID3"
        0x03, 0x00, // v2.3
        0x00, // flags
        0x00, 0x00, 0x00, 0x20, // 标签体 32 字节
      ];
      final result = sniffAudioHead(head);
      expect(result.type, isNull);
      expect(result.skipTo, 42);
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

  group('ID3 套壳：跳标签后看真实格式', () {
    /// 构造 ID3v2 头 + 指定大小的标签体，返回「头 + 体」。
    List<int> id3({required int bodySize, bool footer = false}) {
      final synchsafe = [
        (bodySize >> 21) & 0x7F,
        (bodySize >> 14) & 0x7F,
        (bodySize >> 7) & 0x7F,
        bodySize & 0x7F,
      ];
      return [
        0x49, 0x44, 0x33, // "ID3"
        0x03, 0x00, // v2.3
        footer ? 0x10 : 0x00, // flags
        ...synchsafe,
        ...List<int>.filled(bodySize, 0),
      ];
    }

    test('id3TagLength 解析 synchsafe 长度（含 10 字节头）', () {
      // 长度 0 → 只有 10 字节头
      expect(id3TagLength(id3(bodySize: 0)), 10);
      // 长度 200
      expect(id3TagLength(id3(bodySize: 200)), 210);
      // 超过单字节 7 位能表示的范围
      expect(id3TagLength(id3(bodySize: 100000)), 100010);
      // 带 footer 的 v2.4 多 10 字节
      expect(id3TagLength(id3(bodySize: 200, footer: true)), 220);
    });

    test('不是 ID3 时返回 null', () {
      expect(id3TagLength('fLaC'.codeUnits + [0, 0, 0, 0, 0, 0]), isNull);
      expect(id3TagLength(const [0x49, 0x44]), isNull);
    });

    test('遇到 ID3 不当成 MP3，而是要求跳到标签之后', () {
      final head = id3(bodySize: 200).sublist(0, 12);
      final result = sniffAudioHead(head);
      expect(result.type, isNull, reason: 'ID3 套壳的可能是 FLAC，不能直接判成 audio/mpeg');
      expect(result.skipTo, 210);
    });

    test('无套壳的裸 MP3 仍直接判为 audio/mpeg', () {
      final result = sniffAudioHead([0xFF, 0xFB, 0x90, 0x64]);
      expect(result.type, 'audio/mpeg');
      expect(result.skipTo, isNull);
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

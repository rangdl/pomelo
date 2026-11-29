import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/playback/domain/direct_source.dart';
import 'package:pomelo/shared/settings/audio_quality.dart';

/// 条目自带直链的取值规则，对齐 MusicFree 官方 `getMediaSource` 的兜底顺序。
void main() {
  test('按当前档位取 qualities 里的直链', () {
    final item = {
      'qualities': {
        'high': {'url': 'https://cdn.test/high.mp3'},
        'standard': {'url': 'https://cdn.test/std.mp3'},
      },
    };
    expect(directTrackUrl(item, AudioQuality.high), 'https://cdn.test/high.mp3');
    expect(
      directTrackUrl(item, AudioQuality.standard),
      'https://cdn.test/std.mp3',
    );
  });

  test('当前档位缺失时降级，但低品不会升到高品', () {
    final item = {
      'qualities': {
        'standard': {'url': 'https://cdn.test/std.mp3'},
      },
    };
    // 请求无损 → 退到 standard。
    expect(
      directTrackUrl(item, AudioQuality.lossless),
      'https://cdn.test/std.mp3',
    );
    // 请求低品 → 不允许用 standard（那是升档）。
    expect(directTrackUrl(item, AudioQuality.low), isNull);
  });

  test('qualities 支持直接是字符串的写法', () {
    final item = {
      'qualities': {'high': 'https://cdn.test/high.mp3'},
    };
    expect(directTrackUrl(item, AudioQuality.high), 'https://cdn.test/high.mp3');
  });

  test('没有任何 qualities 时退回顶层 url', () {
    expect(
      directTrackUrl({'url': 'https://cdn.test/a.mp3'}, AudioQuality.high),
      'https://cdn.test/a.mp3',
    );
  });

  test('空串、相对路径、非字符串都视为无直链', () {
    expect(directTrackUrl({'url': ''}, AudioQuality.high), isNull);
    expect(directTrackUrl({'url': '   '}, AudioQuality.high), isNull);
    expect(directTrackUrl({'url': '/relative/path.mp3'}, AudioQuality.high), isNull);
    expect(directTrackUrl({'url': 123}, AudioQuality.high), isNull);
    expect(directTrackUrl(const {}, AudioQuality.high), isNull);
  });

  test('qualities 里无效值时继续往后找', () {
    final item = {
      'qualities': {
        'high': {'url': ''},
        'standard': {'url': 'https://cdn.test/std.mp3'},
      },
    };
    expect(
      directTrackUrl(item, AudioQuality.high),
      'https://cdn.test/std.mp3',
    );
  });
}

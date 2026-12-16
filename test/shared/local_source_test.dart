import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/models/local_source.dart';

void main() {
  group('localArchiveFileName', () {
    test('歌名 + 歌手，非法字符替换为下划线', () {
      expect(
        localArchiveFileName(
          title: 'A/B:C*?',
          artist: 'D"E<F>G|H',
          extension: 'mp3',
        ),
        'A_B_C__ - D_E_F_G_H.mp3',
      );
    });

    test('空字段自动省略', () {
      expect(
        localArchiveFileName(title: '', artist: '歌手', extension: 'flac'),
        '歌手.flac',
      );
      expect(
        localArchiveFileName(title: '歌名', artist: '', extension: 'flac'),
        '歌名.flac',
      );
      expect(
        localArchiveFileName(title: '', artist: '', extension: 'mp3'),
        '未知歌曲.mp3',
      );
    });

    test('过长文件名截断到 120 字符', () {
      final name = localArchiveFileName(
        title: '歌' * 200,
        artist: '',
        extension: 'mp3',
      );
      expect(name.length, 124); // 120 + ".mp3"
    });
  });

  group('audioExtensionOfMime', () {
    test('常见音频 MIME 映射', () {
      expect(audioExtensionOfMime('audio/flac'), 'flac');
      expect(audioExtensionOfMime('audio/x-flac'), 'flac');
      expect(audioExtensionOfMime('audio/mp4'), 'm4a');
      expect(audioExtensionOfMime('audio/x-m4a'), 'm4a');
      expect(audioExtensionOfMime('audio/ogg'), 'ogg');
      expect(audioExtensionOfMime('audio/opus'), 'ogg');
      expect(audioExtensionOfMime('audio/wav'), 'wav');
      expect(audioExtensionOfMime('audio/aac'), 'aac');
      expect(audioExtensionOfMime('audio/webm'), 'webm');
      expect(audioExtensionOfMime('audio/mpeg'), 'mp3');
      expect(audioExtensionOfMime(null), 'mp3');
    });
  });

  group('isAudioMime', () {
    test('audio/* 与 video/* 视为音频容器', () {
      expect(isAudioMime('audio/mpeg'), isTrue);
      expect(isAudioMime('video/mp4'), isTrue);
      expect(isAudioMime('image/jpeg'), isFalse);
      expect(isAudioMime(null), isFalse);
    });
  });
}

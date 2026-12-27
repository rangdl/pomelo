import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/media_adapter.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

Track _track(Map<String, Object?> raw) => Track(
  title: '晴天',
  artists: const ['周杰伦'],
  trackSources: [TrackSource(id: '1', pluginId: 'p', raw: raw)],
);

void main() {
  test('取原始条目里的分享链接', () {
    expect(
      shareLinkOfTrack(_track({'link': 'https://music.example.com/song/1'})),
      'https://music.example.com/song/1',
    );
    expect(
      shareLinkOfTrack(_track({'shareLink': 'https://a.example.com/x'})),
      'https://a.example.com/x',
    );
  });

  test('不拿带签名的音频直链 url', () {
    expect(
      shareLinkOfTrack(_track({'url': 'https://cdn.example.com/a.mp3?sig=1'})),
      '',
    );
  });

  test('非 http(s) 链接忽略', () {
    expect(shareLinkOfTrack(_track({'link': 'javascript:alert(1)'})), '');
    expect(shareLinkOfTrack(_track({'link': 'not a url'})), '');
  });

  test('没有来源或没有链接时返回空串', () {
    expect(shareLinkOfTrack(const Track(title: '晴天')), '');
    expect(shareLinkOfTrack(_track({})), '');
  });
}

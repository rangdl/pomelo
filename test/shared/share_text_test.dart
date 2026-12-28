import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/share/share_text.dart';

Track _track({String title = '晴天', List<String> artists = const ['周杰伦']}) =>
    Track(title: title, artists: artists);

void main() {
  test('标题 + 歌手', () {
    expect(buildTrackShareText(_track()), '晴天 - 周杰伦');
  });

  test('多位歌手用宿主连接符拼接', () {
    expect(
      buildTrackShareText(_track(artists: const ['周杰伦', '费玉清'])),
      '晴天 - 周杰伦、费玉清',
    );
  });

  test('没有歌手时只输出标题', () {
    expect(buildTrackShareText(_track(artists: const [])), '晴天');
  });

  test('标题为空时兜底为未知歌曲', () {
    expect(buildTrackShareText(_track(title: '', artists: const [])), '未知歌曲');
  });

  test('有分享链接时另起一行附上', () {
    expect(
      buildTrackShareText(_track(), link: 'https://example.com/song/1'),
      '晴天 - 周杰伦\nhttps://example.com/song/1',
    );
  });

  test('链接为空白时不追加空行', () {
    expect(buildTrackShareText(_track(), link: '   '), '晴天 - 周杰伦');
  });
}

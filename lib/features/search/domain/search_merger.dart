import '../../../shared/models/track.dart';
import '../../library/domain/matcher.dart';

/// 把多音源返回的曲目合并成「同一首曲目挂多条来源」。
///
/// 判定顺序：
/// 1. 先按来源 identity 精确命中：同一条来源重复出现直接去重；
/// 2. 未命中再用 [matchTracks]（标题 + 歌手 + 版本 + 时长）判断是否同一首；
/// 3. 命中时用 [Track.mergeWith] 追加来源，保留先出现的展示字段与结果顺序。
///
/// 纯函数，不依赖 Riverpod / 插件运行时，单测可直接覆盖。
List<Track> mergeTrackResults(List<Track> existing, Iterable<Track> incoming) {
  final out = List<Track>.of(existing);
  final keys = <MatchKeys>[
    for (final track in out)
      computeMatchKeys(title: track.title, artists: track.artists),
  ];

  for (final track in incoming) {
    var index = -1;
    final identity = track.identity;
    if (identity.isNotEmpty) {
      for (var i = 0; i < out.length; i++) {
        if (out[i].trackSources.any((s) => s.identity == identity)) {
          index = i;
          break;
        }
      }
    }
    if (index < 0) {
      final incomingKeys = computeMatchKeys(
        title: track.title,
        artists: track.artists,
      );
      for (var i = 0; i < out.length; i++) {
        final result = matchTracks(
          newKeys: incomingKeys,
          newArtists: track.artists,
          newDuration: track.duration,
          newTitle: track.title,
          candidateKeys: keys[i],
          candidateArtists: out[i].artists,
          candidateDuration: out[i].duration,
          candidateTitle: out[i].title,
        );
        if (result.canMerge) {
          index = i;
          break;
        }
      }
    }
    if (index < 0) {
      out.add(track);
      keys.add(computeMatchKeys(title: track.title, artists: track.artists));
      continue;
    }
    final merged = out[index].mergeWith(track);
    out[index] = merged;
    keys[index] = computeMatchKeys(
      title: merged.title,
      artists: merged.artists,
    );
  }
  return out;
}

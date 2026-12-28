import '../../../shared/models/track.dart';

/// 按评分对曲目排序（歌单按评分视图用）。
///
/// 规则：评分高的在前；未评分排最后；同分（含都未评分）保持原顺序，
/// 不依赖 Dart 排序是否稳定。
List<Track> sortTracksByRating(List<Track> tracks, Map<int, int> ratings) {
  final indexed = [
    for (var i = 0; i < tracks.length; i++) (index: i, track: tracks[i]),
  ];
  indexed.sort((a, b) {
    final leftId = a.track.id;
    final rightId = b.track.id;
    final leftRating = leftId == null ? null : ratings[leftId];
    final rightRating = rightId == null ? null : ratings[rightId];
    if (leftRating == rightRating) return a.index.compareTo(b.index);
    if (leftRating == null) return 1;
    if (rightRating == null) return -1;
    return rightRating.compareTo(leftRating);
  });
  return [for (final entry in indexed) entry.track];
}

import '../models/track.dart';

/// 曲目分享文本：「标题 - 歌手」；有分享链接时另起一行附上。
///
/// 只有标题/歌手是宿主模型里的稳定字段；链接由调用方从兼容层取出后传入
/// （`Track` 自己不存链接，也不允许 UI 直接读插件原始条目）。
String buildTrackShareText(Track track, {String link = ''}) {
  final rawTitle = track.title.trim();
  final title = rawTitle.isEmpty ? '未知歌曲' : rawTitle;
  final artist = track.artist.trim();
  final head = artist.isEmpty ? title : '$title - $artist';
  final url = link.trim();
  return url.isEmpty ? head : '$head\n$url';
}

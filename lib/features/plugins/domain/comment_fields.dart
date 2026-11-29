/// MusicFree 评论条目的字段解析。
///
/// 官方 `IMedia.ICommentItem` 的字段是 `nickName` / `avatar` / `comment` /
/// `like` / `createAt`（**毫秒**时间戳）/ `location` / `replies`。
/// 宿主早期只认 `nickname` / `likeCount`，与内置插件实际返回完全对不上，
/// 表现为用户名恒为「匿名」、赞数不显示、时间显示成一串数字。
///
/// 这里做成纯函数：字段兼容规则与时间格式化和 UI 解耦，方便单测。
library;

/// 评论作者名。
String commentAuthor(Map<String, dynamic> comment) => _first(
  comment,
  const ['nickName', 'nickname', 'userName', 'user'],
  '匿名',
);

/// 评论正文。
String commentBody(Map<String, dynamic> comment) =>
    _first(comment, const ['comment', 'content', 'text']);

/// 评论者头像（为空时 UI 用占位）。
String commentAvatar(Map<String, dynamic> comment) =>
    _first(comment, const ['avatar', 'avatarUrl']);

/// IP 归属地（部分平台没有）。
String commentLocation(Map<String, dynamic> comment) =>
    _first(comment, const ['location']);

/// 点赞数（官方字段是 `like`，少数插件给 `likeCount`）。
String commentLikes(Map<String, dynamic> comment) =>
    _first(comment, const ['like', 'likeCount', 'likedCount']);

/// 楼中楼回复（只取一层，避免深层递归）。
List<Map<String, dynamic>> commentReplies(Map<String, dynamic> comment) {
  final replies = comment['replies'];
  if (replies is! List) return const [];
  return replies.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList();
}

/// 子评论条数。
///
/// 优先取插件显式给的计数（`replyCount` 等），没有就用 `replies` 的长度。
/// 两者都没有时返回 0，UI 据此决定是否显示「N 条评论」入口。
int commentReplyCount(Map<String, dynamic> comment) {
  for (final key in const ['replyCount', 'replyNum', 'subCommentCount']) {
    final raw = comment[key];
    final value = raw is num ? raw : num.tryParse('${raw ?? ''}');
    if (value != null && value > 0) return value.round();
  }
  return commentReplies(comment).length;
}

/// 点赞数（数值形态，用于排序或判断是否显示）。
int commentLikeCount(Map<String, dynamic> comment) {
  final raw = comment['like'] ?? comment['likeCount'] ?? comment['likedCount'];
  final value = raw is num ? raw : num.tryParse('${raw ?? ''}');
  return value == null || value < 0 ? 0 : value.round();
}

/// 把评论时间戳格式化成可读文案。
///
/// 官方 `createAt` 是毫秒；部分插件给秒级。用 `1e11` 作分界：
/// 1e11 毫秒 ≈ 1973 年，1e11 秒 ≈ 5138 年，不会把两种单位判反。
/// 一个月内显示相对时间，更早的显示日期。
String commentTimeText(dynamic raw, {DateTime? now}) {
  final value = raw is num ? raw : num.tryParse('${raw ?? ''}');
  if (value == null || value <= 0) return '';
  final millis = value < 1e11 ? (value * 1000).round() : value.round();
  final time = DateTime.fromMillisecondsSinceEpoch(millis);
  final current = now ?? DateTime.now();
  final diff = current.difference(time);
  if (diff.isNegative || diff.inMinutes < 1) return '刚刚';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
  if (diff.inDays < 1) return '${diff.inHours} 小时前';
  if (diff.inDays < 30) return '${diff.inDays} 天前';
  final local = time.toLocal();
  final mm = '${local.month}'.padLeft(2, '0');
  final dd = '${local.day}'.padLeft(2, '0');
  return '${local.year}-$mm-$dd';
}

String _first(
  Map<String, dynamic> map,
  List<String> keys, [
  String fallback = '',
]) {
  for (final key in keys) {
    final value = map[key];
    if (value == null) continue;
    final text = '$value'.trim();
    // 插件常把缺失字段写成字面量 "null"/"undefined"，一并视为空。
    if (text.isEmpty || text == 'null' || text == 'undefined') continue;
    return text;
  }
  return fallback;
}

import '../../../shared/models/comment.dart';
import 'raw_utils.dart';

/// 把插件返回的评论条目归一成宿主 [Comment]。
///
/// MusicFree 官方字段是 `nickName` / `avatar` / `comment` / `like` /
/// `createAt`（毫秒）/ `location` / `replies`，这里统一吸收各插件的变体。
Comment commentFromPlugin(Map raw) {
  final replies = <Comment>[];
  final rawReplies = raw['replies'];
  if (rawReplies is List) {
    for (final item in rawReplies.whereType<Map>()) {
      replies.add(commentFromPlugin(item));
    }
  }
  return Comment(
    author: firstText(raw, const [
      'nickName',
      'nickname',
      'userName',
      'user',
    ], '匿名'),
    body: firstText(raw, const ['comment', 'content', 'text']),
    avatar: firstText(raw, const ['avatar', 'avatarUrl']),
    likes: _likeCount(raw),
    createAt: dateFromEpoch(raw['createAt'] ?? raw['createTime']),
    location: firstText(raw, const ['location']),
    replies: replies,
    replyCount: _explicitReplyCount(raw),
  );
}

int _likeCount(Map raw) {
  final value = intOf(raw['like'] ?? raw['likeCount'] ?? raw['likedCount']);
  return value == null || value < 0 ? 0 : value;
}

int? _explicitReplyCount(Map raw) {
  for (final key in const ['replyCount', 'replyNum', 'subCommentCount']) {
    final value = intOf(raw[key]);
    if (value != null && value > 0) return value;
  }
  return null;
}

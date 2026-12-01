/// 评论。字段以宿主展示为准，插件字段差异在兼容层消化。
class Comment {
  const Comment({
    required this.author,
    required this.body,
    this.avatar = '',
    this.likes = 0,
    this.createAt,
    this.location = '',
    this.replies = const <Comment>[],
    this.replyCount,
  });

  /// 作者名，缺失时兼容层填「匿名」。
  final String author;

  /// 评论正文。
  final String body;

  /// 头像 URL。
  final String avatar;

  /// 点赞数。
  final int likes;

  /// 发布时间；插件秒/毫秒时间戳由兼容层统一成 DateTime。
  final DateTime? createAt;

  /// IP 归属地，部分平台没有。
  final String location;

  /// 楼中楼回复，只保留一层，防止深层递归。
  final List<Comment> replies;

  /// 插件显式给的子评论数；为 null 时展示层可用 replies.length。
  final int? replyCount;

  /// 展示用子评论数。
  int get effectiveReplyCount => replyCount ?? replies.length;
}

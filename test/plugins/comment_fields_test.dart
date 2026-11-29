import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/domain/comment_fields.dart';

/// 评论字段按 MusicFree 官方 `ICommentItem` 解析。
///
/// 回归点：早期实现只认 `nickname` / `likeCount`，而内置插件
/// （fengsui-wy/kg/kw、qishui、migu）全部返回 `nickName` / `like`，
/// 结果用户名恒为「匿名」、赞数永远不显示。
void main() {
  group('官方字段', () {
    final official = <String, dynamic>{
      'id': 'c1',
      'nickName': '听友',
      'avatar': 'https://img.test/a.jpg',
      'comment': '好听',
      'like': 12,
      'createAt': 1735689600000,
      'location': '广东',
    };

    test('nickName 与 like 必须被识别', () {
      expect(commentAuthor(official), '听友');
      expect(commentBody(official), '好听');
      expect(commentAvatar(official), 'https://img.test/a.jpg');
      expect(commentLikes(official), '12');
      expect(commentLocation(official), '广东');
    });

    test('毫秒时间戳按相对时间显示，不会原样输出数字', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1735689600000 + 3600000);
      expect(commentTimeText(1735689600000, now: now), '1 小时前');
      // 超过 30 天显示日期。
      final later = DateTime.fromMillisecondsSinceEpoch(
        1735689600000 + 60 * 86400000,
      );
      expect(commentTimeText(1735689600000, now: later), '2025-01-01');
    });
  });

  group('兼容其它写法', () {
    test('秒级时间戳会被识别', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1735689600 * 1000 + 120000);
      expect(commentTimeText(1735689600, now: now), '2 分钟前');
    });

    test('缺字段时给出占位而不是 null', () {
      expect(commentAuthor(const {}), '匿名');
      expect(commentBody(const {}), '');
      expect(commentAvatar(const {}), '');
      expect(commentLikes(const {}), '');
      expect(commentLocation(const {}), '');
      expect(commentReplies(const {}), isEmpty);
    });

    test('字面量 null/undefined 视为缺失', () {
      final comment = <String, dynamic>{
        'nickName': 'null',
        'comment': 'undefined',
      };
      expect(commentAuthor(comment), '匿名');
      expect(commentBody(comment), '');
    });

    test('旧字段名（nickname / likeCount）仍然可用', () {
      final legacy = <String, dynamic>{
        'nickname': '旧版',
        'content': '正文',
        'likeCount': 3,
      };
      expect(commentAuthor(legacy), '旧版');
      expect(commentBody(legacy), '正文');
      expect(commentLikes(legacy), '3');
    });

    test('楼中楼被解析成 Map 列表', () {
      final comment = <String, dynamic>{
        'replies': [
          {'nickName': '回复者', 'comment': '同感'},
          'not a map',
        ],
      };
      final replies = commentReplies(comment);
      expect(replies, hasLength(1));
      expect(commentAuthor(replies.single), '回复者');
    });

    test('未来的时间显示「刚刚」而不是负数天', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1735689600000 - 60000);
      expect(commentTimeText(1735689600000, now: now), '刚刚');
    });
  });
}

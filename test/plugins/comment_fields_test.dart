import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/compat/comment_adapter.dart';
import 'package:pomelo/features/plugins/domain/comment_fields.dart';

/// 评论字段按 MusicFree 官方 `ICommentItem` 归一成宿主 [Comment]。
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
      final comment = commentFromPlugin(official);
      expect(comment.author, '听友');
      expect(comment.body, '好听');
      expect(comment.avatar, 'https://img.test/a.jpg');
      expect(comment.likes, 12);
      expect(comment.location, '广东');
    });

    test('毫秒时间戳归一成 DateTime', () {
      final comment = commentFromPlugin(official);
      expect(
        comment.createAt,
        DateTime.fromMillisecondsSinceEpoch(1735689600000),
      );
    });

    test('毫秒时间戳按相对时间显示，不会原样输出数字', () {
      final time = DateTime.fromMillisecondsSinceEpoch(1735689600000);
      final now = DateTime.fromMillisecondsSinceEpoch(1735689600000 + 3600000);
      expect(commentTimeText(time, now: now), '1 小时前');
      // 超过 30 天显示日期。
      final later = DateTime.fromMillisecondsSinceEpoch(
        1735689600000 + 60 * 86400000,
      );
      expect(commentTimeText(time, now: later), '2025-01-01');
    });
  });

  group('兼容其它写法', () {
    test('秒级时间戳会被识别', () {
      final comment = commentFromPlugin({'createAt': 1735689600});
      expect(
        comment.createAt,
        DateTime.fromMillisecondsSinceEpoch(1735689600000),
      );
      final now = DateTime.fromMillisecondsSinceEpoch(
        1735689600 * 1000 + 120000,
      );
      expect(commentTimeText(comment.createAt, now: now), '2 分钟前');
    });

    test('time（Unix 秒）在没有 createAt/createTime 时使用', () {
      final comment = commentFromPlugin({'time': 1735689600});
      expect(
        comment.createAt,
        DateTime.fromMillisecondsSinceEpoch(1735689600000),
      );
    });

    test('缺字段时给出占位而不是 null', () {
      final comment = commentFromPlugin(const {});
      expect(comment.author, '匿名');
      expect(comment.body, '');
      expect(comment.avatar, '');
      expect(comment.likes, 0);
      expect(comment.location, '');
      expect(comment.replies, isEmpty);
    });

    test('字面量 null/undefined 视为缺失', () {
      final comment = commentFromPlugin(<String, dynamic>{
        'nickName': 'null',
        'comment': 'undefined',
      });
      expect(comment.author, '匿名');
      expect(comment.body, '');
    });

    test('旧字段名（nickname / likeCount）仍然可用', () {
      final comment = commentFromPlugin(<String, dynamic>{
        'nickname': '旧版',
        'content': '正文',
        'likeCount': 3,
      });
      expect(comment.author, '旧版');
      expect(comment.body, '正文');
      expect(comment.likes, 3);
    });

    test('楼中楼被解析成 Comment 列表', () {
      final comment = commentFromPlugin(<String, dynamic>{
        'replies': [
          {'nickName': '回复者', 'comment': '同感'},
          'not a map',
        ],
      });
      expect(comment.replies, hasLength(1));
      expect(comment.replies.single.author, '回复者');
    });

    test('未来的时间显示「刚刚」而不是负数天', () {
      final time = DateTime.fromMillisecondsSinceEpoch(1735689600000);
      final now = DateTime.fromMillisecondsSinceEpoch(1735689600000 - 60000);
      expect(commentTimeText(time, now: now), '刚刚');
    });
  });
}

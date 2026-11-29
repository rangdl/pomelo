import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/logging/log_record.dart';

LogRecord mk({
  required String message,
  LogLevel level = LogLevel.error,
  LogModule module = LogModule.proxy,
  Map<String, String> fields = const {},
  String? trace,
  DateTime? time,
}) => LogRecord(
  time: time ?? DateTime(2026, 11, 29, 21, 25),
  level: level,
  module: module,
  message: message,
  fields: fields,
  trace: trace,
);

void main() {
  group('describeError 归类', () {
    test('证书校验失败识别为 TLS 问题', () {
      expect(
        describeError(
          Exception(
            'HandshakeException: Handshake error in client '
            '(OS Error: CERTIFICATE_VERIFY_FAILED)',
          ),
        ),
        'TLS证书校验失败',
      );
    });

    test('超时', () {
      expect(describeError(Exception('Connection timed out')), '超时');
    });

    test('连接失败', () {
      expect(
        describeError(
          Exception('SocketException: Connection refused'),
        ),
        '网络连接失败',
      );
    });

    test('未知类型回退到运行时类型名', () {
      expect(describeError(ArgumentError('bad')), isNotEmpty);
    });

    test('null 不抛异常', () {
      expect(describeError(null), '未知错误');
    });
  });

  group('LogRecord 渲染与聚合键', () {
    test('formatLine 包含级别、模块、字段与重复次数', () {
      final record = mk(
        message: '封面下载失败',
        fields: {'host': 'img.example.com', 'kind': 'TLS证书校验失败'},
        trace: 'p1a2',
      ).copyWith(repeat: 37);
      final line = record.formatLine();
      expect(line, contains('[E]'));
      expect(line, contains('proxy'));
      expect(line, contains('trace=p1a2'));
      expect(line, contains('host=img.example.com'));
      expect(line, contains('×37'));
    });

    test('聚合键忽略时间与 detail，只认级别/模块/链路/消息/字段', () {
      final a = mk(message: 'x', fields: {'h': 'a'});
      final b = mk(
        message: 'x',
        fields: {'h': 'a'},
        time: DateTime(2026, 12, 1),
      );
      expect(a.groupKey, b.groupKey);
    });

    test('字段不同则不合并', () {
      final a = mk(message: 'x', fields: {'h': 'a'});
      final b = mk(message: 'x', fields: {'h': 'b'});
      expect(a.groupKey, isNot(b.groupKey));
    });
  });

  group('LogAggregator 刷屏合并', () {
    test('同键连续日志合并成计数，不再输出新行', () {
      final agg = LogAggregator();
      final t0 = DateTime(2026, 11, 29, 21, 25, 0);

      final first = agg.add(mk(message: '封面失败', time: t0));
      expect(first.emit, isNotNull);
      expect(first.bump, isNull);

      final second = agg.add(
        mk(message: '封面失败', time: t0.add(const Duration(seconds: 1))),
      );
      expect(second.emit, isNull);
      expect(second.bump?.repeat, 2);

      final third = agg.add(
        mk(message: '封面失败', time: t0.add(const Duration(seconds: 2))),
      );
      expect(third.bump?.repeat, 3);
    });

    test('超出时间窗重新输出一行', () {
      final agg = LogAggregator(window: const Duration(seconds: 10));
      final t0 = DateTime(2026, 11, 29, 21, 25, 0);
      agg.add(mk(message: '封面失败', time: t0));
      final later = agg.add(
        mk(message: '封面失败', time: t0.add(const Duration(seconds: 30))),
      );
      expect(later.emit, isNotNull);
      expect(later.emit?.repeat, 1);
    });

    test('不同字段各自计数，互不干扰', () {
      final agg = LogAggregator();
      final t0 = DateTime(2026, 11, 29, 21, 25, 0);
      agg.add(mk(message: 'x', fields: {'h': 'a'}, time: t0));
      final other = agg.add(
        mk(message: 'x', fields: {'h': 'b'}, time: t0),
      );
      expect(other.emit, isNotNull);
      expect(other.emit?.repeat, 1);
    });
  });

  group('LogModule 解析', () {
    test('精确匹配', () {
      expect(LogModule.parse('proxy'), LogModule.proxy);
    });

    test('旧格式 plugin/xxx 归到 plugin', () {
      expect(LogModule.parse('plugin/foo'), LogModule.plugin);
    });

    test('未知模块回退 app', () {
      expect(LogModule.parse('whatever'), LogModule.app);
    });
  });

  group('工具函数', () {
    test('hostOf 取主机名', () {
      expect(hostOf('https://a.b.com/x/y?z=1'), 'a.b.com');
    });

    test('elide 超长截断', () {
      expect(elide('a' * 200, max: 10), 'aaaaaaaaaa…');
    });

    test('elide 不超长时原样返回', () {
      expect(elide('abc', max: 10), 'abc');
    });
  });
}

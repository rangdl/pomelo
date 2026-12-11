import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/platform/window_host.dart';

/// 窗口能力：非 Windows 平台必须是安全的空实现。
///
/// 这些能力由 Windows runner 的 `window_features.cpp` 提供，其它平台没有
/// 对应的原生实现。调用方不判断平台，所以空实现必须真的什么都不做、
/// 也不抛异常——否则会在 Android/iOS 上崩。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('非 Windows 空实现', () {
    test('报告不支持', () {
      expect(const UnsupportedWindowHost().isSupported, isFalse);
    });

    test('所有方法都是安全的 no-op', () async {
      const host = UnsupportedWindowHost();
      await host.setTaskbarProgress(0.5);
      await host.setTaskbarProgress(null);
      await host.setCloseToTray(true);
      await host.setTrayVisible(true);
    });
  });

  group('MethodChannel 实现', () {
    late List<MethodCall> calls;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('pomelo/window'), (
            call,
          ) async {
            calls.add(call);
            return null;
          });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('pomelo/window'), null);
    });

    test('进度值夹到 0..1', () async {
      const host = MethodChannelWindowHost();
      await host.setTaskbarProgress(1.5);
      await host.setTaskbarProgress(-0.5);

      expect(calls, hasLength(2));
      expect(calls[0].arguments['value'], 1.0);
      expect(calls[1].arguments['value'], 0.0);
    });

    test('null 进度传 -1 表示清除', () async {
      const host = MethodChannelWindowHost();
      await host.setTaskbarProgress(null);
      // 用 -1 而不是 null：与「0%」区分开，原生侧靠符号判断清除。
      expect(calls.single.arguments['value'], -1.0);
    });

    test('关闭到托盘与托盘显隐各自转发', () async {
      const host = MethodChannelWindowHost();
      await host.setCloseToTray(true);
      await host.setTrayVisible(false);

      expect(calls[0].method, 'setCloseToTray');
      expect(calls[0].arguments['enabled'], isTrue);
      expect(calls[1].method, 'setTrayVisible');
      expect(calls[1].arguments['visible'], isFalse);
    });

    test('通道异常不向外抛', () async {
      // 原生侧没实现（如旧版 runner）时不能把异常抛给调用方：
      // 任务栏进度是锦上添花，托盘设置失败也只该记日志。
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('pomelo/window'), (
            call,
          ) async {
            throw PlatformException(code: 'unimplemented');
          });

      const host = MethodChannelWindowHost();
      await expectLater(host.setTaskbarProgress(0.5), completes);
      await expectLater(host.setCloseToTray(true), completes);
      await expectLater(host.setTrayVisible(true), completes);
    });
  });
}

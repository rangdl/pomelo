import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/platform/desktop_lyric_window.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('pomelo/desktop_lyric');

  group('非 Windows 空实现', () {
    test('报告不支持且全部方法为安全 no-op', () async {
      const host = UnsupportedDesktopLyricWindowHost();
      expect(host.isSupported, isFalse);
      await host.show(x: 1, y: 2);
      await host.hide();
      await host.setOptions(locked: true, clickThrough: true);
      await host.setLyric('{}');
      await host.setPosition(const Duration(seconds: 1));
      await expectLater(host.boundsChanged, emitsDone);
    });
  });

  group('MethodChannel 实现', () {
    late List<MethodCall> calls;
    late MethodChannelDesktopLyricWindowHost host;

    setUp(() {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return null;
          });
      host = MethodChannelDesktopLyricWindowHost();
    });

    tearDown(() {
      host.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('show 携带保存的坐标，未保存时不传坐标键', () async {
      await host.show();
      await host.show(x: 10, y: 20);

      expect(calls[0].method, 'show');
      expect(calls[0].arguments, isEmpty);
      expect(calls[1].arguments['x'], 10.0);
      expect(calls[1].arguments['y'], 20.0);
    });

    test('hide / setOptions / setLyric / setPosition 转发到原生', () async {
      await host.hide();
      await host.setOptions(locked: true, clickThrough: false);
      await host.setLyric('{"v":1}');
      await host.setPosition(const Duration(milliseconds: 1234));

      expect(calls.map((c) => c.method), [
        'hide',
        'setOptions',
        'setLyric',
        'setPosition',
      ]);
      expect(calls[1].arguments['locked'], isTrue);
      expect(calls[1].arguments['clickThrough'], isFalse);
      expect(calls[2].arguments, '{"v":1}');
      expect(calls[3].arguments, 1234);
    });

    test('原生 onBoundsChanged 转发为 boundsChanged 流', () async {
      final bounds = <DesktopLyricBounds>[];
      final sub = host.boundsChanged.listen(bounds.add);
      addTearDown(sub.cancel);

      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('onBoundsChanged', {'x': 120.5, 'y': -8.0}),
            ),
            (_) {},
          );
      await Future<void>.delayed(Duration.zero);

      expect(bounds, hasLength(1));
      expect(bounds.single.x, 120.5);
      expect(bounds.single.y, -8.0);
    });

    test('原生异常不向外抛', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw PlatformException(code: 'unimplemented');
          });

      await expectLater(host.show(), completes);
      await expectLater(host.hide(), completes);
      await expectLater(
        host.setOptions(locked: false, clickThrough: false),
        completes,
      );
      await expectLater(host.setLyric('{}'), completes);
      await expectLater(
        host.setPosition(const Duration(seconds: 2)),
        completes,
      );
    });
  });
}

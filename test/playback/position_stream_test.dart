import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // 与 AudioPlayerService._withCurrent 相同：订阅瞬间先给出当前值。
  // 源流是广播流（服务层已统一订阅 mpv 并转发）。
  Stream<T> withCurrent<T>(Stream<T> source, T Function() current) {
    return Stream<T>.multi((controller) {
      controller.add(current());
      final sub = source.listen(
        controller.add,
        onError: controller.addError,
        onDone: controller.close,
      );
      controller.onCancel = sub.cancel;
    });
  }

  test('订阅瞬间补发当前值，暂停时不会停在 0', () async {
    final source = StreamController<Duration>.broadcast();
    var current = const Duration(seconds: 42);
    final stream = withCurrent(source.stream, () => current);

    // 源流不再发射（模拟暂停），订阅者仍应立刻拿到真实进度。
    final first = await stream.first;
    expect(first, const Duration(seconds: 42));

    await source.close();
  });

  test('补发之后继续转发源流事件', () async {
    final source = StreamController<Duration>.broadcast();
    final stream = withCurrent(source.stream, () => Duration.zero);
    final received = <Duration>[];
    final sub = stream.listen(received.add);

    source.add(const Duration(seconds: 1));
    source.add(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);

    expect(received, [
      Duration.zero,
      const Duration(seconds: 1),
      const Duration(seconds: 2),
    ]);
    await sub.cancel();
    await source.close();
  });

  test('多个订阅者都能收到广播源的事件', () async {
    final source = StreamController<Duration>.broadcast();
    final stream = withCurrent(source.stream, () => Duration.zero);
    final a = <Duration>[];
    final b = <Duration>[];
    final subA = stream.listen(a.add);
    final subB = stream.listen(b.add);

    source.add(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);

    expect(a.last, const Duration(seconds: 5));
    expect(b.last, const Duration(seconds: 5));

    await subA.cancel();
    await subB.cancel();
    await source.close();
  });
}

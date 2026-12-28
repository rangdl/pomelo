import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/widgets/retryable_network_image.dart';

/// 1x1 透明 PNG。
final _transparentPng = Uint8List.fromList(<int>[
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

/// 可控的图片 provider：前几次失败，之后返回透明图片。
class _FlakyImageProvider extends ImageProvider<_FlakyKey> {
  _FlakyImageProvider(this.failuresLeft);

  int failuresLeft;
  int loads = 0;

  @override
  Future<_FlakyKey> obtainKey(ImageConfiguration configuration) async {
    return _FlakyKey(this);
  }

  @override
  ImageStreamCompleter loadImage(_FlakyKey key, ImageDecoderCallback decode) {
    return OneFrameImageStreamCompleter(_load());
  }

  Future<ImageInfo> _load() async {
    loads++;
    if (failuresLeft > 0) {
      failuresLeft--;
      throw StateError('boom');
    }
    final codec = await decodeImageFromList(_transparentPng);
    return ImageInfo(image: codec);
  }
}

class _FlakyKey {
  _FlakyKey(this.provider);
  final _FlakyImageProvider provider;

  @override
  bool operator ==(Object other) => identical(this, other);
  @override
  int get hashCode => identityHashCode(this);
}

void main() {
  testWidgets('加载失败后自动重试，恢复后显示图片且不残留定时器', (tester) async {
    final provider = _FlakyImageProvider(1);
    var errors = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: RetryableNetworkImage(
          url: 'https://img.example/cover.jpg',
          providerFor: (_, _) => provider,
          errorBuilder: (_, _, _) {
            errors++;
            return const SizedBox(width: 10, height: 10);
          },
        ),
      ),
    );
    await tester.pump();
    expect(errors, greaterThan(0));

    // 等待退避定时器触发重试。
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(provider.loads, greaterThanOrEqualTo(2));

    // 卸载组件树，验证 dispose 释放了定时器（测试框架会断言无残留 Timer）。
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('失败后回到前台会立即重试，不等退避定时器', (tester) async {
    final provider = _FlakyImageProvider(1);
    await tester.pumpWidget(
      MaterialApp(
        home: RetryableNetworkImage(
          url: 'https://img.example/cover.jpg',
          providerFor: (_, _) => provider,
          errorBuilder: (_, _, _) => const SizedBox(width: 10, height: 10),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(provider.loads, 1);

    // 模拟长时间后台后回到前台：不等 2 秒退避，立即再试一次。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(provider.loads, greaterThanOrEqualTo(2));

    await tester.pumpWidget(const SizedBox());
  });
}

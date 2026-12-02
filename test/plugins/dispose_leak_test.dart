import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';

/// 验证 `PluginHost.close()` 会先发 `dispose` 消息让 worker 释放 QuickJS
/// 的 native 内存，而不是直接 kill isolate。native 内存无法用 Dart 侧断言，
/// 这里用进程 RSS（仅 Linux 可用）做「不随次数线性增长」的宽松检查。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const source = '''
module.exports = {
  platform: 'dispose-test',
  version: '1.0.0',
  search: async () => ({ isEnd: true, data: [] }),
};
''';

  int rssKb() {
    try {
      final statm = File('/proc/self/statm').readAsStringSync().split(' ');
      final pages = int.parse(statm[1]);
      return (pages * 4); // Linux 页大小通常 4KB，单位 KB。
    } catch (_) {
      return -1;
    }
  }

  test('反复 create/loadPlugin/dispose 不抛错，RSS 不随次数线性增长', () async {
    // 先热身一次，排除首次 JIT/动态库加载的固定开销。
    await _cycle(source);

    final before = rssKb();
    for (var i = 0; i < 12; i++) {
      await _cycle(source);
    }
    final after = rssKb();

    // 仅 Linux 有 /proc；其它平台只验证「不抛错」。
    if (before > 0 && after > 0) {
      final growthMb = (after - before) / 1024;
      // 每次泄漏可达 64MB，12 次若全泄漏会增长数百 MB；阈值放在 96MB，
      // 抓到「明显线性泄漏」即可，不放宽到无意义。
      expect(
        growthMb < 96,
        isTrue,
        reason:
            '12 次 create/dispose 后 RSS 增长 ${growthMb.toStringAsFixed(1)}MB，疑似 native 泄漏',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}

Future<void> _cycle(String source) async {
  final rt = await PomeloPluginRuntime.create();
  try {
    await rt.loadPlugin(source, name: 'dispose-test');
  } finally {
    await rt.dispose();
  }
}

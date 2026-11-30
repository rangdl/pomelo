import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late PluginRepository repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pomelo_plugin_repo_test');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    PluginRepository.resetInstance();
    repo = await PluginRepository.open();
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('对不存在的插件 id 调用变更方法不抛异常（并发删除防崩）', () async {
    // 插件尚未安装即调用各种 setter，均应按「不存在则忽略」处理而非抛
    // StateError: No element。
    await expectLater(repo.setEnabled('ghost', true), completes);
    await expectLater(repo.setAllowFallback('ghost', true), completes);
    await expectLater(repo.setDisableResolve('ghost', true), completes);
    await expectLater(repo.clearUpdateLog('ghost'), completes);
    await expectLater(
      repo.setUserSourceKeys('ghost', ['kg']),
      completes,
    );
    await expectLater(
      repo.setUserVariables('ghost', {'k': 'v'}),
      completes,
    );
    await expectLater(
      repo.setAuth(
        'ghost',
        credentials: {'token': 't'},
      ),
      completes,
    );
    await expectLater(repo.clearAuth('ghost'), completes);
  });

  test('open 为进程单例：多次 open 返回同一实例', () async {
    final a = await PluginRepository.open();
    final b = await PluginRepository.open();
    expect(identical(a, b), isTrue);
  });
}

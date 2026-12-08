import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LibraryDatabase db;
  late PluginRepository repo;

  setUp(() async {
    // 用内存库：真实文件库会让并行跑的测试互相看到对方的插件表。
    db = LibraryDatabase.memory();
    PluginRepository.resetInstance();
    PluginRepository.attachDatabase(db);
    repo = await PluginRepository.open();
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    await db.close();
  });

  test('对不存在的插件 id 调用变更方法不抛异常（并发删除防崩）', () async {
    // 插件尚未安装即调用各种 setter，均应按「不存在则忽略」处理而非抛
    // StateError: No element。
    await expectLater(repo.setEnabled('ghost', true), completes);
    await expectLater(repo.setAllowFallback('ghost', true), completes);
    await expectLater(repo.setDisableResolve('ghost', true), completes);
    await expectLater(repo.clearUpdateLog('ghost'), completes);
    await expectLater(repo.setUserSourceKeys('ghost', ['kg']), completes);
    await expectLater(repo.setUserVariables('ghost', {'k': 'v'}), completes);
    await expectLater(
      repo.setAuth('ghost', credentials: {'token': 't'}),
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

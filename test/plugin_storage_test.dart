import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/runtime/plugin_storage.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('pomelo-storage-test');
  });

  tearDown(() {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {
      // 忽略清理失败。
    }
  });

  test('set/get 跨实例持久化', () {
    final first = PluginStorage(dir, 'pm.source.test');
    first.set('token', {'value': 'abc', 'at': 1});
    first.set('cursor', 3);

    final second = PluginStorage(dir, 'pm.source.test');
    expect(second.get('token'), {'value': 'abc', 'at': 1});
    expect(second.get('cursor'), 3);
    expect(second.has('missing'), isFalse);
    expect(second.get('missing'), isNull);
  });

  test('remove/keys/clear', () {
    final storage = PluginStorage(dir, 'pm.source.test');
    storage.set('a', 1);
    storage.set('b', 2);
    expect(storage.keys(), ['a', 'b']);
    expect(storage.remove('a'), isTrue);
    expect(storage.remove('a'), isFalse);
    expect(storage.keys(), ['b']);

    storage.clear();
    expect(storage.keys(), isEmpty);
    expect(PluginStorage(dir, 'pm.source.test').keys(), isEmpty);
  });

  test('插件之间互不影响', () {
    PluginStorage(dir, 'pm.source.one').set('k', 1);
    PluginStorage(dir, 'pm.source.two').set('k', 2);
    expect(PluginStorage(dir, 'pm.source.one').get('k'), 1);
    expect(PluginStorage(dir, 'pm.source.two').get('k'), 2);
  });

  test('非法 key 与超限值抛 STORAGE_ERROR', () {
    final storage = PluginStorage(dir, 'pm.source.test');
    expect(() => storage.set('', 1), throwsA(isA<PluginStorageException>()));
    expect(
      () => storage.set('x' * 200, 1),
      throwsA(isA<PluginStorageException>()),
    );
    expect(
      () => storage.set('big', 'x' * (PluginStorage.maxValueBytes + 1)),
      throwsA(isA<PluginStorageException>()),
    );
  });

  test('损坏文件以空表启动并留档', () {
    File('${dir.path}/${PluginStorage.fileNameFor('pm.source.test')}')
        .writeAsStringSync('{bad json');
    final storage = PluginStorage(dir, 'pm.source.test');
    expect(storage.keys(), isEmpty);
    expect(
      dir.listSync().where((e) => e.path.contains('.corrupt-')),
      isNotEmpty,
    );
  });
}

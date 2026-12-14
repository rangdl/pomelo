import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/shared/storage/json_file_store.dart';

void main() {
  late Directory dir;
  late File file;
  late JsonFileStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pomelo_store_test');
    file = File('${dir.path}/data.json');
    store = JsonFileStore(file);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('文件不存在时读取返回 null', () async {
    expect(await store.read(), isNull);
  });

  test('写入后能原样读回，并带 schemaVersion 包装', () async {
    await store.write({
      'a': 1,
      'list': [1, 2, 3],
    });
    expect(await store.read(), {
      'a': 1,
      'list': [1, 2, 3],
    });
    final raw = jsonDecode(await file.readAsString()) as Map;
    expect(raw['schemaVersion'], JsonFileStore.schemaVersion);
  });

  test('兼容旧版裸 JSON', () async {
    await file.writeAsString('{"legacy":true}');
    expect(await store.read(), {'legacy': true});
  });

  test('主文件损坏时回退到备份', () async {
    await store.write({'v': 1});
    await store.write({'v': 2}); // 此时 .bak 是 {"v":1}
    await file.writeAsString('{ 坏了');
    expect(await store.read(), {'v': 1});
  });

  test('主文件已损坏时，新写入不得用坏内容覆盖 .bak', () async {
    await store.write({'v': 1});
    await store.write({'v': 2}); // .bak = {"v":1}，是好数据
    // 模拟进程被杀 / 磁盘写满留下的半个文件。
    await file.writeAsString('{ 坏了');

    await store.write({'v': 3});

    // 主文件已是新内容，但关键在 .bak 仍保留着最后一份**可解析**的数据：
    // 若这次写入之后主文件再坏，还能回退到 {"v":1}（第二次写入时备份的）。
    final bak = File('${file.path}.bak');
    expect(jsonDecode(await bak.readAsString()), {
      'schemaVersion': JsonFileStore.schemaVersion,
      'data': {'v': 1},
    });
    // 备份内容必须还能被 read 回退使用。
    await file.writeAsString('{ 又坏了');
    expect(await store.read(), {'v': 1});
  });

  test('来自更高版本的数据视为不可用', () async {
    await file.writeAsString(
      jsonEncode({
        'schemaVersion': 99,
        'data': {'x': 1},
      }),
    );
    expect(await store.read(), isNull);
  });

  test('连续写入按顺序落盘，最后写入生效', () async {
    await Future.wait([
      store.write({'n': 1}),
      store.write({'n': 2}),
      store.write({'n': 3}),
    ]);
    expect(await store.read(), {'n': 3});
  });

  test('write 成功返回 true', () async {
    expect(await store.write({'ok': 1}), isTrue);
  });

  test('写入失败返回 false（目标父路径被同名文件占位）', () async {
    // 让 store 的父目录无法创建：把父路径做成一个普通文件。
    final blockedDir = Directory('${dir.path}/blocked');
    await File(blockedDir.path).writeAsString('not a dir');
    final failing = JsonFileStore(File('${blockedDir.path}/child/data.json'));
    expect(await failing.write({'x': 1}), isFalse);
  });
}

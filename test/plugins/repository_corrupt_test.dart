import 'dart:convert';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';

/// 插件列表损坏时的容错与保护。
///
/// 关键点：一条脏记录不能连累整批；整批都解析不出来时必须进入只读保护，
/// 否则下一次写操作会用空列表覆盖库，用户的插件就此消失。
///
/// 数据现在落在 `library.sqlite` 的 `plugins` 表（存整条 JSON payload），
/// 所以这里直接往内存库里塞坏 payload 来构造场景。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LibraryDatabase db;

  setUp(() {
    db = LibraryDatabase.memory();
    PluginRepository.resetInstance();
    PluginRepository.attachDatabase(db);
  });

  tearDown(() async {
    PluginRepository.resetInstance();
    await db.close();
  });

  /// 往库里塞一条记录；[enabled] 与 [position] 不影响本测试的判定。
  Future<void> seed(List<Map<String, dynamic>> payloads) async {
    for (final (index, payload) in payloads.indexed) {
      await db
          .into(db.plugins)
          .insert(
            PluginsCompanion.insert(
              id: '${payload['id']}',
              payload: jsonEncode(payload),
              enabled: const Value(true),
              position: Value(index),
            ),
          );
    }
  }

  Future<List<String>> readIds() async {
    final rows = await (db.select(
      db.plugins,
    )..orderBy([(p) => OrderingTerm.asc(p.position)])).get();
    return [for (final r in rows) r.id];
  }

  test('单条损坏记录被跳过，其余插件正常加载', () async {
    await seed([
      {'id': 'ok-1', 'name': '正常一', 'source': '// a', 'platform': 'p1'},
      // id 是数字：PluginRecord.fromJson 会抛 TypeError。
      {'id': 42, 'name': '坏记录'},
      {'id': 'ok-2', 'name': '正常二', 'source': '// b', 'platform': 'p2'},
    ]);

    final repo = await PluginRepository.open();
    expect(repo.plugins.map((p) => p.id), ['ok-1', 'ok-2']);
    expect(repo.skippedRecords, 1);
    expect(repo.writeProtected, isFalse);
  });

  test('全部记录损坏时进入只读保护，写操作不覆盖库', () async {
    await seed([
      {'id': 1, 'name': '坏一'},
      {'id': 2, 'name': '坏二'},
    ]);

    final repo = await PluginRepository.open();
    expect(repo.plugins, isEmpty);
    expect(repo.writeProtected, isTrue);

    // 触发一次写操作（原本会把空列表写回库）。
    await repo.setEnabled('ghost', true);

    // 库内容必须原样保留。
    expect(await readIds(), ['1', '2']);
  });

  test('占位插件行不显示在插件列表里，也不触发只读保护', () async {
    await seed([
      {'id': 'ok-1', 'name': '正常插件', 'source': '// a', 'platform': 'p1'},
    ]);
    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm.ghost',
            payload: jsonEncode(placeholderPluginPayload('pm.ghost')),
            position: const Value(1),
          ),
        );

    final repo = await PluginRepository.open();
    expect(repo.plugins.map((p) => p.id), ['ok-1']);
    expect(repo.writeProtected, isFalse);
  });

  test('只有占位行时正常加载为空列表，不进入只读保护', () async {
    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm.ghost',
            payload: jsonEncode(placeholderPluginPayload('pm.ghost')),
          ),
        );

    final repo = await PluginRepository.open();
    expect(repo.plugins, isEmpty);
    expect(repo.writeProtected, isFalse);
  });

  test('插件保存不删除占位行，来源引用保持有效', () async {
    await db
        .into(db.plugins)
        .insert(
          PluginsCompanion.insert(
            id: 'pm.ghost',
            payload: jsonEncode(placeholderPluginPayload('pm.ghost')),
            position: const Value(1),
          ),
        );
    // 一条引用占位插件的来源。
    await db.customStatement(
      'INSERT INTO tracks(id, uid, title, created_at, updated_at) '
      "VALUES (1, 'uid-1', '晴天', 0, 0)",
    );
    await db.customStatement(
      'INSERT INTO track_sources(track_id, origin_kind, plugin_id, '
      'external_id, origin_key, added_at) '
      "VALUES (1, 'plugin', 'pm.ghost', 'abc', 'kg:abc', 0)",
    );

    final repo = await PluginRepository.open();
    await repo.setEnabled('pm.ghost', true);

    // 占位行必须还在，来源的 plugin_id 不能被 SET NULL 清空。
    final pluginRow = await (db.select(
      db.plugins,
    )..where((p) => p.id.equals('pm.ghost'))).getSingleOrNull();
    expect(pluginRow, isNotNull);
    final source = await db.select(db.trackSources).getSingle();
    expect(source.pluginId, 'pm.ghost');
  });
}

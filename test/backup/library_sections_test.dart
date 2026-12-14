import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/library_backup_sections.dart';
import 'package:pomelo/features/library/data/database.dart';

/// 备份 section 的写入语义。
void main() {
  late LibraryDatabase db;
  late LibraryBackupSections sections;

  setUp(() {
    db = LibraryDatabase.memory();
    sections = LibraryBackupSections(db);
  });

  tearDown(() => db.close());

  test('恢复插件：中途失败时整体回滚，旧列表原样保留', () async {
    // 先有一份可用的旧插件列表。
    await sections.importPlugins([
      {'id': 'pm.keep', 'name': '保留的插件', 'enabled': true},
    ]);
    expect((await db.select(db.plugins).get()).length, 1);

    // 第二条的 payload 里塞一个不可 JSON 序列化的值，写入会抛错。
    // 当前实现先删后插，抛错时旧列表已被删掉，用户就只剩半套插件。
    await expectLater(
      sections.importPlugins([
        {'id': 'pm.new-1', 'name': '新的', 'enabled': true},
        {'id': 'pm.new-2', 'name': '坏的', 'bad': Object()},
      ]),
      throwsA(isA<Object>()),
    );

    // 关键：旧列表必须还在，而不是被清空或只写进一半。
    final rows = await db.select(db.plugins).get();
    expect(rows.length, 1, reason: '失败应整体回滚，而不是留下半套插件');
    expect(rows.single.id, 'pm.keep');
  });

  test('恢复插件：成功后按数组顺序写 position', () async {
    await sections.importPlugins([
      {'id': 'pm.a', 'name': 'A', 'enabled': true},
      {'id': 'pm.b', 'name': 'B', 'enabled': false},
    ]);

    final rows = await db.select(db.plugins).get();
    expect(rows.length, 2);
    final byId = {for (final r in rows) r.id: r};
    expect(byId['pm.a']!.position, 0);
    expect(byId['pm.b']!.position, 1);
    expect(byId['pm.b']!.enabled, isFalse);
  });
}

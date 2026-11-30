import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';

void main() {
  group('BackupBundle 编解码', () {
    test('正常往返：manifest 与各 section 完整保留', () {
      final bundle = BackupBundle(
        manifest: BackupManifest(
          format: BackupBundle.currentFormat,
          createdAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
          appVersion: '0.1.18+19',
          os: 'ios',
          contains: const ['settings', 'favorites'],
        ),
        sections: const {
          'settings': {'themeMode': 'dark'},
          'favorites': [
            {'id': 'a', 'title': '歌'},
          ],
        },
      );

      final decoded = BackupBundle.decode(bundle.encode());
      expect(decoded.manifest.format, BackupBundle.currentFormat);
      expect(decoded.manifest.appVersion, '0.1.18+19');
      expect(decoded.contains, ['settings', 'favorites']);
      expect((decoded.sections['settings'] as Map)['themeMode'], 'dark');
      expect((decoded.sections['favorites'] as List).length, 1);
    });

    test('只保留 manifest.contains 中声明的数据项（多余字段被忽略）', () {
      final bytes = utf8.encode(
        jsonEncode({
          'manifest': {
            'format': 1,
            'createdAt': '2026-01-01T00:00:00Z',
            'appVersion': '1',
            'os': 'ios',
            'contains': ['favorites'],
          },
          'favorites': [],
          'history': [1, 2, 3],
        }),
      );
      final decoded = BackupBundle.decode(bytes);
      expect(decoded.sections.containsKey('favorites'), isTrue);
      expect(decoded.sections.containsKey('history'), isFalse);
    });

    test('格式版本高于当前 → 拒绝恢复', () {
      final bytes = utf8.encode(
        jsonEncode({
          'manifest': {
            'format': BackupBundle.currentFormat + 1,
            'createdAt': '2026-01-01T00:00:00Z',
            'appVersion': '9',
            'os': 'ios',
            'contains': const <String>[],
          },
        }),
      );
      expect(
        () => BackupBundle.decode(bytes),
        throwsA(isA<BackupFormatException>()),
      );
    });

    test('非 JSON / 缺 manifest → 抛格式异常', () {
      expect(
        () => BackupBundle.decode(utf8.encode('not json')),
        throwsA(isA<BackupFormatException>()),
      );
      expect(
        () => BackupBundle.decode(utf8.encode('{"foo":1}')),
        throwsA(isA<BackupFormatException>()),
      );
    });
  });
}

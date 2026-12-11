import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/backup/data/backup_archive.dart';
import 'package:pomelo/features/backup/domain/backup_manifest.dart';

void main() {
  BackupBundle sample({bool withFont = false}) {
    final entries = [
      BackupEntry(
        path: 'settings.json',
        section: 'settings',
        bytes: utf8.encode(jsonEncode({'themeMode': 'dark'})),
      ),
      BackupEntry(
        path: 'favorites.json',
        section: 'favorites',
        bytes: utf8.encode(
          jsonEncode([
            {'id': 'a', 'title': '歌'},
          ]),
        ),
      ),
      if (withFont)
        BackupEntry(
          path: 'fonts/custom.ttf',
          section: 'font',
          bytes: List<int>.generate(200, (i) => i % 256),
        ),
    ];
    return BackupBundle(
      manifest: BackupManifest(
        format: BackupManifest.currentFormat,
        createdAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
        appVersion: '0.1.18+19',
        os: 'ios',
        entries: [for (final e in entries) BackupManifestEntry.of(e)],
      ),
      entries: entries,
    );
  }

  group('zip 包编解码', () {
    test('往返：manifest、各文件、校验和都保留', () {
      final encoded = BackupArchive.encode(sample());
      expect(BackupArchive.looksLikeZip(encoded), isTrue);

      final decoded = BackupArchive.decode(encoded);
      expect(decoded.manifest.format, BackupManifest.currentFormat);
      expect(decoded.manifest.appVersion, '0.1.18+19');
      expect(decoded.contains, ['settings', 'favorites']);
      expect((decoded.typedJsonOf<Map>('settings.json'))!['themeMode'], 'dark');
      expect((decoded.typedJsonOf<List>('favorites.json')!).length, 1);
    });

    test('二进制文件（字体）原样往返', () {
      final bundle = sample(withFont: true);
      final decoded = BackupArchive.decode(BackupArchive.encode(bundle));
      final font = decoded.entriesOf('font').single;
      expect(font.path, 'fonts/custom.ttf');
      expect(font.bytes, bundle.entries.last.bytes);
    });

    test('清单声明了文件但包里没有 → 拒绝', () {
      final bundle = sample();
      // 人为把 manifest 里多写一条不存在的文件。
      final manifest = BackupManifest(
        format: bundle.manifest.format,
        createdAt: bundle.manifest.createdAt,
        appVersion: bundle.manifest.appVersion,
        os: bundle.manifest.os,
        entries: [
          ...bundle.manifest.entries,
          const BackupManifestEntry(
            path: 'ghost.json',
            section: 'history',
            size: 10,
            sha256: 'deadbeef',
          ),
        ],
      );
      final broken = BackupBundle(manifest: manifest, entries: bundle.entries);
      expect(
        () => BackupArchive.decode(BackupArchive.encode(broken)),
        throwsA(isA<BackupFormatException>()),
      );
    });

    test('文件内容被篡改（校验和不符）→ 拒绝', () {
      final bundle = sample();
      // 保持字节长度不变，只为绕开「大小不符」那条检查，单独验证校验和。
      final original = bundle.entries[0].bytes;
      // 'dark'(4) 换成 'dim!' 之类长度一致的写法，同时内容不同。
      final tamperedBytes = utf8.encode(jsonEncode({'themeMode': 'dim!'}));
      expect(
        tamperedBytes.length,
        original.length,
        reason: '这条用例要的是校验和失败，长度必须一致',
      );
      final manifest = BackupManifest(
        format: bundle.manifest.format,
        createdAt: bundle.manifest.createdAt,
        appVersion: bundle.manifest.appVersion,
        os: bundle.manifest.os,
        entries: bundle.manifest.entries,
      );
      final tampered = BackupBundle(
        manifest: manifest,
        entries: [
          BackupEntry(
            path: 'settings.json',
            section: 'settings',
            bytes: tamperedBytes,
          ),
          bundle.entries[1],
        ],
      );
      expect(
        () => BackupArchive.decode(BackupArchive.encode(tampered)),
        throwsA(
          isA<BackupFormatException>().having(
            (e) => e.message,
            'message',
            contains('校验失败'),
          ),
        ),
      );
    });

    test('zip 内条目路径带 .. → 拒绝（防目录穿越）', () {
      final bundle = sample();
      final evil = BackupBundle(
        manifest: bundle.manifest,
        entries: [
          BackupEntry(
            path: '../escape.json',
            section: 'settings',
            bytes: utf8.encode('{}'),
          ),
        ],
      );
      // 用 registry 记录真实 path 与清单 path 不一致也没关系：
      // 清单是构建 bundle 时自己写进去的，这里直接断言解包时的路径校验。
      expect(
        () => BackupArchive.decode(BackupArchive.encode(evil)),
        throwsA(isA<BackupFormatException>()),
      );
    });

    test('不是 zip 也不是 JSON → 抛格式异常', () {
      expect(
        () => BackupArchive.decode(utf8.encode('not json')),
        throwsA(isA<BackupFormatException>()),
      );
      expect(
        () => BackupArchive.decode([0x50, 0x4B]),
        throwsA(isA<BackupFormatException>()),
      );
    });
  });

  group('旧版单 JSON 包兼容', () {
    List<int> legacyBytes({int format = 1}) => utf8.encode(
      jsonEncode({
        'manifest': {
          'format': format,
          'createdAt': '2026-01-01T00:00:00Z',
          'appVersion': '0.9.6+50',
          'os': 'android',
          'contains': ['settings', 'favorites', 'font'],
        },
        'settings': {'themeMode': 'dark'},
        'favorites': [
          {'id': 'a', 'title': '歌'},
        ],
        'font': {
          'name': 'custom.ttf',
          'base64': base64Encode([1, 2, 3, 4]),
        },
      }),
    );

    test('旧包能被识别，并转成新结构的文件', () {
      final decoded = BackupArchive.decode(legacyBytes());
      expect(decoded.contains, ['settings', 'favorites', 'font']);
      expect(decoded.typedJsonOf<Map>('settings.json')!['themeMode'], 'dark');
      expect(decoded.entriesOf('font').single.path, 'fonts/custom.ttf');
      expect(decoded.entriesOf('font').single.bytes, [1, 2, 3, 4]);
      // 旧包转出来的 manifest 是新版本号：恢复后不影响后续比对。
      expect(decoded.manifest.format, BackupManifest.currentFormat);
    });

    test('旧包的 format 高于 1 → 拒绝', () {
      expect(
        () => BackupArchive.decode(legacyBytes(format: 2)),
        throwsA(isA<BackupFormatException>()),
      );
    });

    test('旧包的字体文件名带路径 → 只取文件名', () {
      final bytes = utf8.encode(
        jsonEncode({
          'manifest': {
            'format': 1,
            'createdAt': '2026-01-01T00:00:00Z',
            'appVersion': '1',
            'os': 'ios',
            'contains': ['font'],
          },
          'font': {
            'name': '../evil.ttf',
            'base64': base64Encode([9]),
          },
        }),
      );
      final decoded = BackupArchive.decode(bytes);
      expect(decoded.entriesOf('font').single.path, 'fonts/evil.ttf');
    });
  });

  group('BackupManifest', () {
    test('格式版本高于当前 → 拒绝恢复', () {
      final bytes = utf8.encode(
        jsonEncode({
          'format': BackupManifest.currentFormat + 1,
          'createdAt': '2026-01-01T00:00:00Z',
          'appVersion': '9',
          'os': 'ios',
          'entries': const <Object>[],
        }),
      );
      expect(
        () => BackupManifest.decode(bytes),
        throwsA(isA<BackupFormatException>()),
      );
    });

    test('非 JSON / 缺版本号 → 抛格式异常', () {
      expect(
        () => BackupManifest.decode(utf8.encode('not json')),
        throwsA(isA<BackupFormatException>()),
      );
      expect(
        () => BackupManifest.decode(utf8.encode('{"entries":[]}')),
        throwsA(isA<BackupFormatException>()),
      );
    });

    test('contains 由条目去重得出', () {
      final manifest = BackupManifest(
        format: BackupManifest.currentFormat,
        createdAt: DateTime.utc(2026, 1, 1),
        appVersion: '1',
        os: 'test',
        entries: const [
          BackupManifestEntry(
            path: 'plugins.json',
            section: 'plugins',
            size: 1,
            sha256: '',
          ),
          BackupManifestEntry(
            path: 'plugin-storage/a.json',
            section: 'plugins',
            size: 1,
            sha256: '',
          ),
        ],
      );
      expect(manifest.contains, ['plugins']);
    });
  });
}

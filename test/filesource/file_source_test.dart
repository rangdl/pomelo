import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/filesource/data/file_scanner.dart';
import 'package:pomelo/features/filesource/data/file_source_repository.dart';
import 'package:pomelo/features/filesource/data/local_file_source.dart';
import 'package:pomelo/features/filesource/domain/file_source.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/shared/models/local_source.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// 假的标签读取器：按文件名返回固定标签，避免依赖 audiotags 原生库。
class _FakeTagReader implements AudioTagReader {
  final Map<String, FileTagData> byPath;

  _FakeTagReader(this.byPath);

  @override
  Future<FileTagData> read(FileSource source, String path, {int? size}) async {
    final tag = byPath[path];
    if (tag == null) throw StateError('未配置标签：$path');
    return tag;
  }
}

/// 用曲目表里的 id 逐条 `loadTrack`，拿到完整的规范实体视图。
Future<List<Track>> _loadAll(
  TrackLibraryRepository repo,
  LibraryDatabase db,
) async {
  final rows = await db.select(db.tracks).get();
  final out = <Track>[];
  for (final row in rows) {
    final t = await repo.loadTrack(row.id);
    if (t != null) out.add(t);
  }
  return out;
}

void main() {
  late Directory tempDir;
  late LibraryDatabase db;
  late TrackLibraryRepository repo;
  late FileSourceRepository fileRepo;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pomelo_fs_test_');
    db = LibraryDatabase.memory();
    repo = TrackLibraryRepository(db);
    fileRepo = FileSourceRepository(db);
  });

  tearDown(() async {
    await db.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<void> writeFile(String relative, List<int> bytes) async {
    final file = File('${tempDir.path}/$relative');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  group('LocalFileSource', () {
    test('list 递归返回相对路径与大小', () async {
      await writeFile('a/one.mp3', [1, 2, 3]);
      await writeFile('two.flac', [4, 5]);
      final source = LocalFileSource(id: 1, rootPath: tempDir.path);

      final entries = await source.list(path: '', recursive: true).toList();
      final files = entries.where((e) => !e.isDirectory).toList();
      expect(files.map((e) => e.path).toSet(), {'a/one.mp3', 'two.flac'});
      expect(files.firstWhere((e) => e.path == 'a/one.mp3').size, 3);
    });

    test('openRead 支持 Range 且返回 contentType', () async {
      final bytes = List<int>.generate(100, (i) => i);
      await writeFile('song.mp3', bytes);
      final source = LocalFileSource(id: 1, rootPath: tempDir.path);

      final whole = await source.openRead('song.mp3');
      expect(whole.totalLength, 100);
      expect(whole.contentType, 'audio/mpeg');
      final all = await whole.stream.expand((c) => c).toList();
      expect(all, bytes);

      final part = await source.openRead(
        'song.mp3',
        range: const ByteRange(10, 19),
      );
      expect(part.totalLength, 100);
      final sliced = await part.stream.expand((c) => c).toList();
      expect(sliced, bytes.sublist(10, 20));
    });

    test('stat 不存在返回 null', () async {
      final source = LocalFileSource(id: 1, rootPath: tempDir.path);
      expect(await source.stat('missing.mp3'), isNull);
    });

    test('同 kind 文件源连续快速创建 20 次都成功且 uid 唯一', () async {
      final ids = <int>[];
      for (var i = 0; i < 20; i++) {
        ids.add(
          await fileRepo.create(
            kind: FileSourceKind.local,
            name: '目录 $i',
            rootPath: tempDir.path,
          ),
        );
      }
      expect(ids.toSet(), hasLength(20));
      final rows = await fileRepo.list();
      expect(rows, hasLength(20));
      final uids = rows.map((r) => r.uid).toList();
      expect(uids.every((u) => u.startsWith('file-source:')), isTrue);
      expect(uids.toSet(), hasLength(20));
    });

    test('openRead 空文件返回空流且 totalLength 为 0', () async {
      await writeFile('empty.mp3', const <int>[]);
      final source = LocalFileSource(id: 1, rootPath: tempDir.path);

      final result = await source.openRead('empty.mp3');
      expect(result.totalLength, 0);
      expect(result.contentType, 'audio/mpeg');
      expect(await result.stream.expand((c) => c).toList(), isEmpty);
    });

    test('openRead 起点越界返回空流且不抛异常', () async {
      final bytes = List<int>.generate(100, (i) => i);
      await writeFile('song.mp3', bytes);
      final source = LocalFileSource(id: 1, rootPath: tempDir.path);

      final result = await source.openRead(
        'song.mp3',
        range: const ByteRange(1000, 2000),
      );
      expect(result.totalLength, 100);
      expect(await result.stream.expand((c) => c).toList(), isEmpty);
    });

    test('openRead end 超过 total 时截断到文件末尾', () async {
      final bytes = List<int>.generate(100, (i) => i);
      await writeFile('song.mp3', bytes);
      final source = LocalFileSource(id: 1, rootPath: tempDir.path);

      final result = await source.openRead(
        'song.mp3',
        range: const ByteRange(90, 200),
      );
      expect(result.totalLength, 100);
      expect(await result.stream.expand((c) => c).toList(), bytes.sublist(90));
    });
  });

  group('FileScanner', () {
    test('扫描本地目录：标签入库、多流派/封面/内嵌歌词、重复扫描幂等', () async {
      await writeFile('周杰伦/晴天.flac', List<int>.filled(32, 7));
      await writeFile('周杰伦/七里香.mp3', List<int>.filled(16, 8));
      final sourceId = await fileRepo.create(
        kind: FileSourceKind.local,
        name: '测试目录',
        rootPath: tempDir.path,
      );
      final row = (await fileRepo.getById(sourceId))!;
      final source = fileRepo.buildSource(row);
      final reader = _FakeTagReader({
        '周杰伦/晴天.flac': FileTagData(
          title: '晴天',
          artist: '周杰伦',
          album: '叶惠美',
          albumArtist: '周杰伦',
          year: 2003,
          genre: '流行/华语',
          trackNumber: 1,
          lyrics: '[00:00.00]晴天歌词',
          coverBytes: Uint8List.fromList([1, 2, 3, 4]),
          audio: AudioProps(
            codec: 'flac',
            sampleRate: 44100,
            bitDepth: 16,
            channels: 2,
            bitrateKbps: 900,
            durationMs: 269000,
          ),
        ),
        '周杰伦/七里香.mp3': const FileTagData(
          title: '七里香',
          artist: '周杰伦/方文山',
          album: '七里香',
          audio: AudioProps(codec: 'mp3', bitrateKbps: 320, durationMs: 299000),
        ),
      });
      final scanner = FileScanner(db: db, repository: repo, tagReader: reader);

      final first = await scanner.scan(source);
      expect(first.errors, isEmpty);
      expect(first.scannedFiles, 2);
      expect(first.skippedFiles, 0);
      expect(first.importedTracks, 2);

      final tracks = await _loadAll(repo, db);
      expect(tracks.length, 2);
      final qingtian = tracks.firstWhere((t) => t.title == '晴天');
      expect(qingtian.album, '叶惠美');
      expect(qingtian.genre, '流行');
      expect(qingtian.sourceOfPlugin(kLocalPluginId), isNull);
      final fs = qingtian.trackSources.singleWhere((s) => s.isFileSource);
      expect(fs.fileSourceId, sourceId);
      expect(fs.filePath, '周杰伦/晴天.flac');
      expect(fs.originKey, 'file:$sourceId:周杰伦/晴天.flac');
      expect(fs.qualityScore, greaterThan(0));

      // 重复扫描：文件未变 → 全部跳过，不重复入库。
      final second = await scanner.scan(source);
      expect(second.scannedFiles, 0);
      expect(second.skippedFiles, 2);
      expect(second.importedTracks, 0);
      expect((await _loadAll(repo, db)).length, 2);

      // force 重扫会重新读标签但合并到同一曲目（不新增）。
      final third = await scanner.scan(source, force: true);
      expect(third.scannedFiles, 2);
      expect((await _loadAll(repo, db)).length, 2);
    });

    test('CUE 分轨：整轨文件拆成多个区间共享 fileId', () async {
      await writeFile('专辑/track01.flac', List<int>.filled(64, 1));
      const cue = '''
REM DATE 2003
PERFORMER "周杰伦"
TITLE "叶惠美"
FILE "track01.flac" WAVE
  TRACK 01 AUDIO
    TITLE "晴天"
    PERFORMER "周杰伦"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "三年二班"
    PERFORMER "周杰伦"
    INDEX 01 04:29:00
''';
      await writeFile('专辑/album.cue', utf8.encode(cue));
      final sourceId = await fileRepo.create(
        kind: FileSourceKind.local,
        name: 'CUE 目录',
        rootPath: tempDir.path,
      );
      final source = fileRepo.buildSource((await fileRepo.getById(sourceId))!);
      final scanner = FileScanner(
        db: db,
        repository: repo,
        tagReader: _FakeTagReader({
          '专辑/track01.flac': const FileTagData(
            title: '整轨',
            artist: '周杰伦',
            audio: AudioProps(durationMs: 600000),
          ),
        }),
      );

      final result = await scanner.scan(source);
      expect(result.errors, isEmpty);
      // 整轨文件被 CUE 引用，只作为容器，不再单独作为整轨曲目入库。
      expect(result.importedTracks, 2);
      final tracks = await _loadAll(repo, db);
      final cueTracks = tracks
          .where((t) => t.trackSources.any((s) => s.cuePath != null))
          .toList();
      expect(cueTracks.length, 2);
      final qingtian = cueTracks.firstWhere((t) => t.title == '晴天');
      final s = qingtian.trackSources.firstWhere((s) => s.isFileSource);
      expect(s.startMs, 0);
      expect(s.endMs, 4 * 60 * 1000 + 29 * 1000);
      expect(s.cuePath, '专辑/album.cue');
      expect(s.fileId, isNotNull);
      final s2 = cueTracks
          .firstWhere((t) => t.title == '三年二班')
          .trackSources
          .firstWhere((s) => s.isFileSource);
      expect(s2.startMs, 269000);
      expect(s2.endMs, isNull);
    });
  });

  group('LibraryItem 入库管线', () {
    test('saveItem 幂等：同一文件源来源重复保存合并为一条曲目', () async {
      final sourceId = await fileRepo.create(
        kind: FileSourceKind.local,
        name: '管线测试',
        rootPath: tempDir.path,
      );
      final item = LibraryItem(
        originKind: kOriginKindFile,
        title: '晴天',
        artists: const ['周杰伦'],
        genres: const ['流行'],
        fileSourceId: sourceId,
        filePath: 'a.flac',
        audio: const AudioProps(codec: 'flac', durationMs: 1000),
        qualityScore: 80,
      );
      final first = await repo.saveItem(item);
      expect(first.created, isTrue);
      final second = await repo.saveItem(item);
      expect(second.created, isFalse);
      expect(second.track.id, first.track.id);
      expect(second.track.trackSources.length, 1);
      final s = second.track.trackSources.single;
      expect(s.isFileSource, isTrue);
      expect(s.filePath, 'a.flac');
      expect(second.track.genre, '流行');
    });

    test('两个不同文件源下同路径 song.flac 各自入库，不互相覆盖', () async {
      final sourceA = await fileRepo.create(
        kind: FileSourceKind.local,
        name: '目录 A',
        rootPath: tempDir.path,
      );
      final sourceB = await fileRepo.create(
        kind: FileSourceKind.local,
        name: '目录 B',
        rootPath: tempDir.path,
      );
      // 标题/歌手故意不同，避免触发规则合并，专注验证来源键不串。
      final itemA = LibraryItem(
        originKind: kOriginKindFile,
        title: '曲目甲',
        artists: const ['歌手甲'],
        fileSourceId: sourceA,
        filePath: 'song.flac',
        audio: const AudioProps(codec: 'flac', durationMs: 1000),
      );
      final itemB = LibraryItem(
        originKind: kOriginKindFile,
        title: '曲目乙',
        artists: const ['歌手乙'],
        fileSourceId: sourceB,
        filePath: 'song.flac',
        audio: const AudioProps(codec: 'mp3', durationMs: 2000),
      );
      final savedA = await repo.saveItem(itemA);
      final savedB = await repo.saveItem(itemB);
      expect(savedA.created, isTrue);
      expect(savedB.created, isTrue);
      expect(savedA.track.id, isNot(savedB.track.id));

      final sourceAId = savedA.track.id!;
      final sourceBId = savedB.track.id!;
      final sourcesA = await repo.loadSources(sourceAId);
      final sourcesB = await repo.loadSources(sourceBId);
      expect(sourcesA, hasLength(1));
      expect(sourcesB, hasLength(1));
      expect(sourcesA.single.fileSourceId, sourceA);
      expect(sourcesB.single.fileSourceId, sourceB);
      expect(sourcesA.single.fileId, isNotNull);
      expect(sourcesB.single.fileId, isNotNull);
      expect(sourcesA.single.fileId, isNot(sourcesB.single.fileId));
      expect(sourcesA.single.identity, 'file:$sourceA:song.flac');
      expect(sourcesB.single.identity, 'file:$sourceB:song.flac');

      // 库里 origin_key 已是带 fileSourceId 的规范格式，且各自 file_source_id 正确。
      final rows = await db.select(db.trackSources).get();
      final rowA = rows.firstWhere((r) => r.trackId == sourceAId);
      final rowB = rows.firstWhere((r) => r.trackId == sourceBId);
      expect(rowA.originKey, 'file:$sourceA:song.flac');
      expect(rowB.originKey, 'file:$sourceB:song.flac');
      expect(rowA.fileSourceId, sourceA);
      expect(rowB.fileSourceId, sourceB);
      expect(rowA.fileId, isNot(rowB.fileId));
    });

    test('旧格式 origin_key=file:song.flac 的行可被兼容读取并规范化', () async {
      final sourceId = await fileRepo.create(
        kind: FileSourceKind.local,
        name: '旧数据目录',
        rootPath: tempDir.path,
      );
      // 构造一条旧格式行：file:<path>，带 fileSourceId。
      final now = DateTime.now().millisecondsSinceEpoch;
      final fileId = await db
          .into(db.files)
          .insert(
            FilesCompanion.insert(
              sourceId: sourceId,
              path: 'song.flac',
              size: 0,
              mtimeMs: 0,
              lastSeenAt: now,
            ),
          );
      final trackId = await db
          .into(db.tracks)
          .insert(
            TracksCompanion.insert(
              uid: 'legacy-track',
              title: '旧歌',
              createdAt: now,
              updatedAt: now,
            ),
          );
      await db
          .into(db.trackSources)
          .insert(
            TrackSourcesCompanion.insert(
              trackId: trackId,
              originKind: kOriginKindFile,
              fileSourceId: Value(sourceId),
              fileId: Value(fileId),
              originKey: 'file:song.flac',
              addedAt: now,
            ),
          );

      // loadSources 输出规范格式的 originKey / identity。
      final loaded = await repo.loadSources(trackId);
      expect(loaded, hasLength(1));
      expect(loaded.single.originKey, 'file:$sourceId:song.flac');
      expect(loaded.single.identity, 'file:$sourceId:song.flac');
      expect(loaded.single.fileSourceId, sourceId);

      // 用旧格式（不带 fileSourceId）的入参再保存同一来源：_findBySource 兼容
      // 命中旧行并合并进已有曲目；随后 _insertFileSource 把库里的旧 origin_key
      // 规范化为带 fileSourceId 的格式，不新增重复行。
      final incoming = LibraryItem(
        originKind: kOriginKindFile,
        title: '旧歌',
        artists: const ['歌手'],
        filePath: 'song.flac',
      );
      final saved = await repo.saveItem(incoming);
      expect(saved.created, isFalse);
      expect(saved.track.id, trackId);
      final rows = await db.select(db.trackSources).get();
      final row = rows.firstWhere((r) => r.trackId == trackId);
      expect(row.originKey, 'file:$sourceId:song.flac');
      expect(rows.where((r) => r.trackId == trackId), hasLength(1));
    });

    test('本地归档 local:<path> 行为保持不变', () async {
      final track = Track(
        title: '归档歌',
        artists: const ['周杰伦'],
        trackSources: const [
          TrackSource(
            id: 'pm.demo',
            pluginId: 'pm.demo',
            originKind: kOriginKindPlugin,
          ),
        ],
      );
      final saved = await repo.save(track);
      final trackId = saved.track.id!;
      final archivePath = '${tempDir.path}/归档歌 - 周杰伦.flac';
      final ok = await repo.attachLocalSource(
        trackId,
        pluginId: kLocalPluginId,
        sourceId: archivePath,
      );
      expect(ok, isTrue);
      final sources = await repo.loadSources(trackId);
      final local = sources.singleWhere((s) => s.pluginId == kLocalPluginId);
      expect(local.originKey, 'local:$archivePath');
      expect(local.identity, 'local:$archivePath');
      final rows = await db.select(db.trackSources).get();
      final row = rows.firstWhere(
        (r) => r.trackId == trackId && r.originKey.startsWith('local:'),
      );
      expect(row.originKey, 'local:$archivePath');
    });

    test('两首同名同歌手、不同来源 identity 的曲目分别入库，uid 不同', () async {
      // 同名同歌手但时长差超过规则容忍度 → 不合并，两条都走新建；
      // 修复前 uid seed 只含标题+歌手，第二首会撞 tracks.uid UNIQUE。
      final first = await repo.save(
        Track(
          title: '晴天',
          artists: const ['周杰伦'],
          duration: const Duration(seconds: 100),
          trackSources: const [
            TrackSource(id: 'abc', pluginId: 'pm.kugou', sourceKey: 'kg'),
          ],
        ),
      );
      final second = await repo.save(
        Track(
          title: '晴天',
          artists: const ['周杰伦'],
          duration: const Duration(seconds: 300),
          trackSources: const [
            TrackSource(id: 'xyz', pluginId: 'pm.qq', sourceKey: 'tx'),
          ],
        ),
      );
      expect(first.created, isTrue);
      expect(second.created, isTrue);
      expect(first.track.id, isNot(second.track.id));
      expect(first.track.uid, isNotEmpty);
      expect(second.track.uid, isNotEmpty);
      expect(first.track.uid, isNot(second.track.uid));
    });
  });
}

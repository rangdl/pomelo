import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/filesource/data/file_scanner.dart';
import 'package:pomelo/features/filesource/data/file_source_repository.dart';
import 'package:pomelo/features/filesource/domain/file_source.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/track_library_repository.dart';
import 'package:pomelo/features/library/domain/library_item.dart';
import 'package:pomelo/shared/models/track.dart';

/// 可计数的假标签读取器：`failOnRead` 为 true 时读取直接抛错，
/// 用来证明跳过路径（未变化文件）不会再去读标签。
class _CountingTagReader implements AudioTagReader {
  _CountingTagReader(this.byPath);

  final Map<String, FileTagData> byPath;
  int readCount = 0;
  bool failOnRead = false;

  @override
  Future<FileTagData> read(FileSource source, String path, {int? size}) async {
    readCount++;
    if (failOnRead) throw StateError('不应在跳过路径读标签：$path');
    final tag = byPath[path];
    if (tag == null) throw StateError('未配置标签：$path');
    return tag;
  }
}

/// 用曲目表里的 id 逐条 `loadTrack`，拿到完整实体视图。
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
    tempDir = await Directory.systemTemp.createTemp('pomelo_scanner_test_');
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

  Future<FileSource> createLocalSource() async {
    final sourceId = await fileRepo.create(
      kind: FileSourceKind.local,
      name: '测试目录',
      rootPath: tempDir.path,
    );
    final row = (await fileRepo.getById(sourceId))!;
    return fileRepo.buildSource(row);
  }

  /// 取某条曲目的封面 hash（通过 tracks.artwork_id → artworks.hash）。
  Future<String?> artworkHashOfTrack(int trackId) async {
    final track = await (db.select(
      db.tracks,
    )..where((t) => t.id.equals(trackId))).getSingle();
    if (track.artworkId == null) return null;
    final artwork = await (db.select(
      db.artworks,
    )..where((a) => a.id.equals(track.artworkId!))).getSingle();
    return artwork.hash;
  }

  /// 取某条曲目的专辑艺人（track_artists role='album_artist'）。
  Future<List<String>> albumArtistsOfTrack(int trackId) async {
    final rows = await (db.select(
      db.trackArtists,
    )..where((a) => a.trackId.equals(trackId))).get();
    final out = <String>[];
    for (final row in rows.where((r) => r.role == 'album_artist')) {
      final artist = await (db.select(
        db.artists,
      )..where((a) => a.id.equals(row.artistId))).getSingle();
      out.add(artist.name);
    }
    return out;
  }

  /// 取某条曲目的内嵌歌词内容。
  Future<List<String>> lyricsOfTrack(int trackId) async {
    final rows = await (db.select(
      db.lyrics,
    )..where((l) => l.trackId.equals(trackId))).get();
    return rows.map((r) => r.content).toList();
  }

  group('parseCueSheet', () {
    test('FILE 带引号：只取引号内文件名', () {
      final sheet = parseCueSheet('''
FILE "track01.flac" WAVE
  TRACK 01 AUDIO
    TITLE "晴天"
    INDEX 01 00:00:00
''');
      expect(sheet.file, 'track01.flac');
    });

    test('FILE 不带引号：不把文件类型 WAVE 并入文件名', () {
      final sheet = parseCueSheet('''
FILE track01.flac WAVE
  TRACK 01 AUDIO
    TITLE "晴天"
    INDEX 01 00:00:00
''');
      expect(sheet.file, 'track01.flac');
    });
  });

  group('FileScanner 标签快照与 CUE', () {
    test('两次扫描 CUE：第二次全部跳过且不读标签，分轨仍保留标签', () async {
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
      final source = await createLocalSource();
      final cover = Uint8List.fromList([9, 8, 7, 6]);
      final reader = _CountingTagReader({
        '专辑/track01.flac': FileTagData(
          title: '整轨',
          artist: '周杰伦',
          album: '叶惠美',
          albumArtist: '周杰伦',
          year: 2003,
          genre: '流行',
          lyrics: '[00:00.00]晴天歌词',
          coverBytes: cover,
          audio: const AudioProps(durationMs: 600000),
        ),
      });
      final scanner = FileScanner(db: db, repository: repo, tagReader: reader);

      final first = await scanner.scan(source);
      expect(first.errors, isEmpty);
      expect(first.importedTracks, 2);
      expect(reader.readCount, 1);

      final tracksAfterFirst = await _loadAll(repo, db);
      final cueTracksFirst = tracksAfterFirst
          .where((t) => t.trackSources.any((s) => s.cuePath != null))
          .toList();
      expect(cueTracksFirst.length, 2);

      final qingtianFirst = cueTracksFirst.firstWhere((t) => t.title == '晴天');
      final trackIdFirst = qingtianFirst.id!;
      final artworkHashFirst = await artworkHashOfTrack(trackIdFirst);
      final lyricsFirst = await lyricsOfTrack(trackIdFirst);
      expect(artworkHashFirst, isNotNull);
      expect(lyricsFirst, contains('[00:00.00]晴天歌词'));

      // 第二次扫描：文件未变全部跳过，标签读取器不应被调用。
      reader.failOnRead = true;
      final beforeReadCount = reader.readCount;
      final second = await scanner.scan(source);
      expect(second.errors, isEmpty, reason: second.errors.join('\n'));
      expect(second.scannedFiles, 0);
      expect(second.skippedFiles, 1);
      expect(reader.readCount, beforeReadCount);

      // 曲目数不变，分轨字段与第一次一致。
      final tracksAfterSecond = await _loadAll(repo, db);
      expect(tracksAfterSecond.length, tracksAfterFirst.length);
      final cueTracksSecond = tracksAfterSecond
          .where((t) => t.trackSources.any((s) => s.cuePath != null))
          .toList();
      expect(cueTracksSecond.length, 2);

      final qingtianSecond = cueTracksSecond.firstWhere((t) => t.title == '晴天');
      expect(qingtianSecond.id, trackIdFirst);
      expect(qingtianSecond.album, '叶惠美');
      expect(qingtianSecond.artists, ['周杰伦']);
      expect(await artworkHashOfTrack(qingtianSecond.id!), artworkHashFirst);
      expect(await lyricsOfTrack(qingtianSecond.id!), lyricsFirst);
      expect(await albumArtistsOfTrack(qingtianSecond.id!), ['周杰伦']);

      final sanNianSecond = cueTracksSecond.firstWhere(
        (t) => t.title == '三年二班',
      );
      expect(sanNianSecond.album, '叶惠美');
      expect(sanNianSecond.artists, ['周杰伦']);
      expect(await artworkHashOfTrack(sanNianSecond.id!), artworkHashFirst);
      expect(await lyricsOfTrack(sanNianSecond.id!), lyricsFirst);
    });

    test('第二次扫描新增 CUE 分轨：跳过整轨时仍用标签快照重建分轨字段', () async {
      await writeFile('专辑/track01.flac', List<int>.filled(64, 1));
      const cueOneTrack = '''
REM DATE 2003
PERFORMER "周杰伦"
TITLE "叶惠美"
FILE track01.flac WAVE
  TRACK 01 AUDIO
    TITLE "晴天"
    PERFORMER "周杰伦"
    INDEX 01 00:00:00
''';
      await writeFile('专辑/album.cue', utf8.encode(cueOneTrack));
      final source = await createLocalSource();
      final reader = _CountingTagReader({
        '专辑/track01.flac': FileTagData(
          title: '整轨',
          artist: '周杰伦',
          album: '叶惠美',
          albumArtist: '周杰伦',
          year: 2003,
          genre: '流行',
          lyrics: '[00:00.00]晴天歌词',
          coverBytes: Uint8List.fromList([9, 8, 7, 6]),
          audio: const AudioProps(durationMs: 600000),
        ),
      });
      final scanner = FileScanner(db: db, repository: repo, tagReader: reader);

      final first = await scanner.scan(source);
      expect(first.errors, isEmpty);
      expect(first.importedTracks, 1);

      // CUE 增加第二轨（音频文件未变），第二次扫描整轨应跳过、不读标签。
      const cueTwoTracks = '''
REM DATE 2003
PERFORMER "周杰伦"
TITLE "叶惠美"
FILE track01.flac WAVE
  TRACK 01 AUDIO
    TITLE "晴天"
    PERFORMER "周杰伦"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "三年二班"
    PERFORMER "周杰伦"
    INDEX 01 04:29:00
''';
      await writeFile('专辑/album.cue', utf8.encode(cueTwoTracks));
      reader.failOnRead = true;
      final second = await scanner.scan(source);
      expect(second.errors, isEmpty, reason: second.errors.join('\n'));
      expect(second.scannedFiles, 0);
      expect(second.skippedFiles, 1);
      final tracks = await _loadAll(repo, db);
      final cueTracks = tracks
          .where((t) => t.trackSources.any((s) => s.cuePath != null))
          .toList();
      expect(cueTracks.length, 2);
      final added = cueTracks.firstWhere((t) => t.title == '三年二班');
      // 新分轨的展示字段必须来自整轨标签快照，而不是文件名/空值。
      expect(added.album, '叶惠美');
      expect(added.artists, ['周杰伦']);
      expect(added.year, 2003);
      expect(added.genre, '流行');
      expect(await artworkHashOfTrack(added.id!), isNotNull);
      expect(await lyricsOfTrack(added.id!), contains('[00:00.00]晴天歌词'));
      expect(await albumArtistsOfTrack(added.id!), ['周杰伦']);
    });

    test('CUE 分轨专辑艺人：整轨无 albumArtist 时回落 CUE 专辑级 PERFORMER', () async {
      await writeFile('专辑/track01.flac', List<int>.filled(64, 1));
      const cue = '''
PERFORMER "群星"
TITLE "合辑"
FILE "track01.flac" WAVE
  TRACK 01 AUDIO
    TITLE "歌曲甲"
    PERFORMER "歌手甲"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "歌曲乙"
    PERFORMER "歌手乙"
    INDEX 01 03:00:00
''';
      await writeFile('专辑/album.cue', utf8.encode(cue));
      final source = await createLocalSource();
      final scanner = FileScanner(
        db: db,
        repository: repo,
        tagReader: _CountingTagReader({
          '专辑/track01.flac': const FileTagData(
            title: '整轨',
            audio: AudioProps(durationMs: 360000),
          ),
        }),
      );

      final result = await scanner.scan(source);
      expect(result.errors, isEmpty);
      final tracks = await _loadAll(repo, db);
      final trackA = tracks.firstWhere((t) => t.title == '歌曲甲');
      expect(await albumArtistsOfTrack(trackA.id!), ['群星']);
      final trackB = tracks.firstWhere((t) => t.title == '歌曲乙');
      expect(await albumArtistsOfTrack(trackB.id!), ['群星']);
    });

    test('旧库行 fingerprint 为空时不算未变化：重扫补齐标签快照', () async {
      await writeFile('a.flac', List<int>.filled(16, 3));
      final source = await createLocalSource();
      final reader = _CountingTagReader({
        'a.flac': const FileTagData(
          title: '旧歌',
          artist: '旧歌手',
          album: '旧专辑',
          audio: AudioProps(codec: 'flac', durationMs: 1000),
        ),
      });
      final scanner = FileScanner(db: db, repository: repo, tagReader: reader);

      final first = await scanner.scan(source);
      expect(first.scannedFiles, 1);
      expect(reader.readCount, 1);

      // 模拟升级前旧库：scan_state 仍为 tagged，但 fingerprint 为空。
      await db.customStatement('UPDATE files SET fingerprint = NULL');
      final second = await scanner.scan(source);
      expect(second.scannedFiles, 1);
      expect(second.skippedFiles, 0);
      expect(reader.readCount, 2);

      final rows = await db.select(db.files).get();
      expect(rows.single.fingerprint, isNotNull);
      final snapshot = jsonDecode(rows.single.fingerprint!) as Map;
      expect(snapshot['title'], '旧歌');
      expect(snapshot['artist'], '旧歌手');
      // 快照不包含封面原始字节。
      expect(snapshot.containsKey('coverBytes'), isFalse);

      // 补齐快照后再次扫描：正常跳过，不再读标签。
      final third = await scanner.scan(source);
      expect(third.scannedFiles, 0);
      expect(third.skippedFiles, 1);
      expect(reader.readCount, 2);
    });
  });
}

/// 文件源扫描器：递归遍历 → 读标签与音频属性 → CUE 拆区间 → 产出
/// [LibraryItem] 交给统一入库管线。
///
/// 流程（`docs/local-library-model-refactor.md` §1.3）：
/// 1. `FileSource.list(recursive: true)` 拿到全部条目；
/// 2. 对比 `files`（按 `source_id + path`）：`size/mtime_ms` 未变且
///    `scan_state='tagged'` 时跳过读标签；
/// 3. 读标签（[AudioTagReader]，默认 audiotags）+ 音频属性 → 写 `files`；
/// 4. `.cue` 解析成多个区间（`start_ms/end_ms/cue_path`），共享同一 `file_id`；
/// 5. 产出 [LibraryItem]（`originKind='file'`）→ `saveItem` 入库；
/// 6. 记录 `file_sources.last_scan_at`；本轮未见的文件不删除（避免误删
///    用户数据），但会标记 `last_seen_at` 便于后续清理。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audiotags/audiotags.dart' as at;
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/track_source.dart';
import '../../backup/data/library_backup_sections.dart';
import '../../library/data/database.dart';
import '../../library/data/track_library_repository.dart';
import '../../library/domain/library_item.dart';
import '../domain/file_source.dart';
import 'local_file_source.dart';

/// 从音频文件读取到的标签与属性。
class FileTagData {
  const FileTagData({
    this.title,
    this.artist,
    this.album,
    this.albumArtist,
    this.year,
    this.genre,
    this.trackNumber,
    this.discNumber,
    this.lyrics,
    this.coverBytes,
    this.coverMimeType,
    this.audio,
  });

  final String? title;
  final String? artist;
  final String? album;
  final String? albumArtist;
  final int? year;
  final String? genre;
  final int? trackNumber;
  final int? discNumber;
  final String? lyrics;
  final Uint8List? coverBytes;
  final String? coverMimeType;
  final AudioProps? audio;
}

/// 标签读取抽象：默认实现依赖 audiotags 原生库，单测可注入假实现。
abstract class AudioTagReader {
  /// 读取单个音频文件的标签；读取失败抛异常，由扫描器记录 `scan_error`。
  ///
  /// [path] 是文件源内的相对路径；[source] 用于本地源拼绝对路径或远端源
  /// 下载到临时文件。
  Future<FileTagData> read(FileSource source, String path, {int? size});
}

/// 基于 audiotags 的默认实现。
class AudiotagsTagReader implements AudioTagReader {
  const AudiotagsTagReader();

  @override
  Future<FileTagData> read(FileSource source, String path, {int? size}) async {
    File? temp;
    try {
      final String localPath;
      if (source is LocalFileSource) {
        localPath = p.join(source.rootPath, p.joinAll(path.split('/')));
      } else {
        // 远端文件：下载到临时文件再读标签（扫描是低频操作，可接受）。
        temp = await _downloadToTemp(source, path);
        localPath = temp.path;
      }
      final tag = await at.AudioTags.read(localPath);
      if (tag == null) return const FileTagData();
      final picture = tag.pictures.isEmpty ? null : tag.pictures.first;
      final audio = _audioFromTag(tag, path, size, localPath);
      return FileTagData(
        title: tag.title,
        artist: tag.trackArtist,
        album: tag.album,
        albumArtist: tag.albumArtist,
        year: tag.year,
        genre: tag.genre,
        trackNumber: tag.trackNumber,
        discNumber: tag.discNumber,
        lyrics: tag.lyrics,
        coverBytes: picture?.bytes,
        coverMimeType: picture == null ? null : _mimeName(picture.mimeType),
        audio: audio,
      );
    } finally {
      if (temp != null) {
        try {
          if (await temp.exists()) await temp.delete();
        } catch (_) {
          // 忽略。
        }
      }
    }
  }

  static Future<File> _downloadToTemp(FileSource source, String path) async {
    final result = await source.openRead(path);
    final dir = await Directory.systemTemp.createTemp('pomelo_tag_');
    final file = File(p.join(dir.path, p.basename(path)));
    final sink = file.openWrite();
    try {
      await sink.addStream(result.stream);
    } finally {
      await sink.close();
    }
    return file;
  }

  static AudioProps _audioFromTag(
    at.Tag tag,
    String path,
    int? size,
    String localPath,
  ) {
    final ext = p.extension(path).toLowerCase().replaceFirst('.', '');
    final codec = _codecOf(ext);
    var bitrateKbps = 0;
    var durationMs = tag.duration ?? 0;
    // 用文件大小与时长估算码率（无损格式没有码率标签时也能估个大概）。
    if (size != null && size > 0 && durationMs > 0) {
      bitrateKbps = ((size * 8) / (durationMs / 1000) / 1000).round();
    }
    int? sampleRate;
    int? bitDepth;
    int? channels;
    // audiotags 1.4.5 的 Tag 未暴露采样率/位深，按扩展名给出已知默认值，
    // 避免无损文件被算成低码率（实际值可在后续替换解析库时补上）。
    if (codec == 'flac' || codec == 'alac' || codec == 'wav') {
      bitDepth = 16;
      sampleRate = 44100;
    }
    if (codec == 'ape') {
      bitDepth = 16;
      sampleRate = 44100;
    }
    if (bitrateKbps <= 0 && codec == 'mp3') {
      bitrateKbps = 128;
    }
    if (bitrateKbps <= 0 && codec == 'aac') {
      bitrateKbps = 128;
    }
    if (bitrateKbps <= 0 && codec == 'opus') {
      bitrateKbps = 96;
    }
    return AudioProps(
      codec: codec,
      sampleRate: sampleRate,
      bitDepth: bitDepth,
      channels: channels,
      bitrateKbps: bitrateKbps > 0 ? bitrateKbps : null,
      durationMs: durationMs > 0 ? durationMs : null,
    );
  }

  static String? _codecOf(String ext) => switch (ext) {
    'mp3' => 'mp3',
    'flac' => 'flac',
    'm4a' || 'mp4' || 'aac' => 'aac',
    'ogg' || 'oga' => 'ogg',
    'opus' => 'opus',
    'wav' => 'wav',
    'ape' => 'ape',
    'wma' => 'wma',
    'aiff' || 'aif' => 'aiff',
    'dsf' || 'dff' => 'dsd',
    _ => ext.isEmpty ? null : ext,
  };

  static String? _mimeName(at.MimeType? mime) => switch (mime) {
    at.MimeType.png => 'image/png',
    at.MimeType.jpeg => 'image/jpeg',
    at.MimeType.gif => 'image/gif',
    at.MimeType.bmp => 'image/bmp',
    at.MimeType.tiff => 'image/tiff',
    null => null,
  };
}

/// 扫描结果摘要。
class FileScanResult {
  const FileScanResult({
    required this.sourceId,
    required this.scannedFiles,
    required this.skippedFiles,
    required this.importedTracks,
    required this.errors,
  });

  final int sourceId;
  final int scannedFiles;
  final int skippedFiles;
  final int importedTracks;
  final List<String> errors;
}

/// 文件源扫描器。
class FileScanner {
  FileScanner({
    required this.db,
    required this.repository,
    this.tagReader = const AudiotagsTagReader(),
  });

  final LibraryDatabase db;
  final TrackLibraryRepository repository;
  final AudioTagReader tagReader;

  /// 扫描一个文件源。
  ///
  /// [force] 为 true 时忽略 `files` 缓存，全部重新读标签。
  Future<FileScanResult> scan(FileSource source, {bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final errors = <String>[];
    var scanned = 0;
    var skipped = 0;
    var imported = 0;

    final existingRows = await (db.select(
      db.files,
    )..where((f) => f.sourceId.equals(source.id))).get();
    final existingByPath = {for (final row in existingRows) row.path: row};

    final audioFiles = <FileEntry>[];
    final cueFiles = <FileEntry>[];
    try {
      await for (final entry in source.list(path: '', recursive: true)) {
        if (entry.isDirectory) continue;
        final ext = p.extension(entry.path).toLowerCase();
        if (isCueExtension(ext)) {
          cueFiles.add(entry);
        } else if (isAudioExtension(ext)) {
          audioFiles.add(entry);
        }
      }
    } catch (e) {
      final message = '列目录失败：$e';
      errors.add(message);
      AppLogger.instance.warn(
        LogModule.storage,
        '文件源扫描列目录失败',
        fields: {'sourceId': '${source.id}', 'kind': describeError(e)},
        exception: e,
      );
      return FileScanResult(
        sourceId: source.id,
        scannedFiles: 0,
        skippedFiles: 0,
        importedTracks: 0,
        errors: errors,
      );
    }

    // 先解析 CUE：被 CUE 引用的整轨音频文件不再单独作为整轨曲目入库，
    // 只读标签写 `files` 供分轨复用（否则整轨与 CUE 第一轨会争同一文件）。
    final parsedCues = <({FileEntry cue, CueSheet sheet, String audioPath})>[];
    for (final cue in cueFiles) {
      try {
        final raw = await _readCueText(source, cue.path);
        final parsed = parseCueSheet(raw);
        final audioPath = _resolveCueAudioPath(cue.path, parsed.file);
        if (audioPath.isEmpty) continue;
        parsedCues.add((cue: cue, sheet: parsed, audioPath: audioPath));
      } catch (e) {
        errors.add('${cue.path}: $e');
        AppLogger.instance.debug(
          LogModule.storage,
          'CUE 解析失败',
          fields: {'path': cue.path, 'kind': describeError(e)},
        );
      }
    }
    final cueAudioPaths = {for (final c in parsedCues) c.audioPath};

    final fileIdByPath = <String, int>{};
    final itemByPath = <String, LibraryItem>{};
    for (final entry in audioFiles) {
      final old = existingByPath[entry.path];
      final unchanged =
          !force &&
          old != null &&
          old.size == entry.size &&
          old.mtimeMs == entry.mtimeMs &&
          old.scanState == 'tagged' &&
          _hasTagFingerprint(old.fingerprint);
      if (unchanged) {
        skipped++;
        fileIdByPath[entry.path] = old.id;
        final cached = _itemFromRow(old, source.id);
        if (cached != null) itemByPath[entry.path] = cached;
        continue;
      }
      scanned++;
      try {
        final tag = await tagReader.read(source, entry.path, size: entry.size);
        final audio = tag.audio;
        final tagHash = _tagHashOf(tag);
        final fileId = await _upsertFileRow(
          sourceId: source.id,
          path: entry.path,
          size: entry.size,
          mtimeMs: entry.mtimeMs,
          tagHash: tagHash,
          audioJson: audio == null ? null : jsonEncode(audio.toJson()),
          fingerprint: _fingerprintOf(tag),
          now: now,
        );
        fileIdByPath[entry.path] = fileId;
        final item = _itemFromTag(
          sourceId: source.id,
          fileId: fileId,
          path: entry.path,
          tag: tag,
        );
        itemByPath[entry.path] = item;
        if (!cueAudioPaths.contains(entry.path)) {
          final saved = await repository.saveItem(item);
          if (saved.track.id != null) imported++;
        }
      } catch (e) {
        errors.add('${entry.path}: $e');
        await _markFileError(source.id, entry.path, entry, '$e', now);
        AppLogger.instance.debug(
          LogModule.storage,
          '文件标签读取失败',
          fields: {'path': entry.path, 'kind': describeError(e)},
        );
      }
    }

    // 处理 CUE：每个分轨共享同一 file_id。
    for (final cueInfo in parsedCues) {
      final cue = cueInfo.cue;
      try {
        final parsed = cueInfo.sheet;
        final audioPath = cueInfo.audioPath;
        final target = audioFiles.where((f) => f.path == audioPath).firstOrNull;
        final fileId = fileIdByPath[audioPath];
        if (target == null || fileId == null) continue;
        final old = existingByPath[audioPath];
        final baseItem =
            itemByPath[audioPath] ??
            (old == null ? null : _itemFromRow(old, source.id));
        if (baseItem == null) continue;
        for (var i = 0; i < parsed.tracks.length; i++) {
          final track = parsed.tracks[i];
          if (track.title.isEmpty && track.index <= 0) continue;
          final endMs = i + 1 < parsed.tracks.length
              ? parsed.tracks[i + 1].startMs
              : null;
          final item = LibraryItem(
            originKind: kOriginKindFile,
            title: track.title.isEmpty
                ? '${baseItem.title} (${track.index})'
                : track.title,
            artists: track.performer.isEmpty
                ? baseItem.artists
                : [track.performer],
            album: track.album.isEmpty ? baseItem.album : track.album,
            // 分轨专辑艺人优先沿用整轨标签里的 albumArtist；整轨没有时
            // 回落到 CUE 专辑级 PERFORMER（如整轨文件未写 albumArtist 标签）。
            albumArtist:
                _nonEmpty(baseItem.albumArtist) ?? _nonEmpty(parsed.performer),
            genres: baseItem.genres,
            year: baseItem.year ?? parsed.year,
            trackNo: track.index > 0 ? track.index : null,
            discNo: baseItem.discNo,
            duration: endMs == null
                ? baseItem.duration
                : Duration(milliseconds: endMs - track.startMs),
            composer: baseItem.composer,
            lyricist: baseItem.lyricist,
            artworkUrl: baseItem.artworkUrl,
            artworkHash: baseItem.artworkHash,
            audio: baseItem.audio,
            qualityScore: baseItem.qualityScore,
            versionTag: baseItem.versionTag,
            fileSourceId: source.id,
            fileId: fileId,
            filePath: audioPath,
            startMs: track.startMs,
            endMs: endMs,
            cuePath: cue.path,
            embeddedLyric: baseItem.embeddedLyric,
          );
          final saved = await repository.saveItem(item);
          if (saved.track.id != null) imported++;
        }
      } catch (e) {
        errors.add('${cue.path}: $e');
        AppLogger.instance.debug(
          LogModule.storage,
          'CUE 解析失败',
          fields: {'path': cue.path, 'kind': describeError(e)},
        );
      }
    }

    await (db.update(
      db.fileSources,
    )..where((s) => s.id.equals(source.id))).write(
      FileSourcesCompanion(lastScanAt: Value(now), updatedAt: Value(now)),
    );
    // 备份恢复后 `track_sources.file_id` 会被置空，等文件源重扫重建 `files`
    // 后按 `(source_id, path)` 回填（见 LibraryBackupSections.relinkFileSourceRows）。
    try {
      await LibraryBackupSections(db).relinkFileSourceRows();
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.storage,
        '文件来源重连失败',
        fields: {'sourceId': '${source.id}', 'kind': describeError(e)},
      );
    }
    AppLogger.instance.info(
      LogModule.storage,
      '文件源扫描完成',
      fields: {
        'sourceId': '${source.id}',
        'scanned': '$scanned',
        'skipped': '$skipped',
        'imported': '$imported',
        'errors': '${errors.length}',
      },
    );
    return FileScanResult(
      sourceId: source.id,
      scannedFiles: scanned,
      skippedFiles: skipped,
      importedTracks: imported,
      errors: errors,
    );
  }

  Future<int> _upsertFileRow({
    required int sourceId,
    required String path,
    required int size,
    required int mtimeMs,
    required String? tagHash,
    required String? audioJson,
    required String? fingerprint,
    required int now,
  }) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM files WHERE source_id = ? AND path = ? LIMIT 1',
          variables: [Variable.withInt(sourceId), Variable.withString(path)],
        )
        .get();
    if (rows.isNotEmpty) {
      final id = rows.first.read<int>('id');
      await db.customStatement(
        "UPDATE files SET size = ?, mtime_ms = ?, tag_hash = ?, "
        "scan_state = 'tagged', scan_error = NULL, audio_json = ?, "
        'fingerprint = ?, last_seen_at = ? WHERE id = ?',
        [size, mtimeMs, tagHash, audioJson, fingerprint, now, id],
      );
      return id;
    }
    await db.customStatement(
      "INSERT INTO files(source_id, path, size, mtime_ms, tag_hash, "
      "scan_state, scan_error, audio_json, fingerprint, last_seen_at) "
      "VALUES (?, ?, ?, ?, ?, 'tagged', NULL, ?, ?, ?)",
      [sourceId, path, size, mtimeMs, tagHash, audioJson, fingerprint, now],
    );
    return _lastInsertId();
  }

  Future<void> _markFileError(
    int sourceId,
    String path,
    FileEntry entry,
    String error,
    int now,
  ) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM files WHERE source_id = ? AND path = ? LIMIT 1',
          variables: [Variable.withInt(sourceId), Variable.withString(path)],
        )
        .get();
    if (rows.isNotEmpty) {
      await db.customStatement(
        "UPDATE files SET size = ?, mtime_ms = ?, scan_state = 'error', "
        'scan_error = ?, last_seen_at = ? WHERE id = ?',
        [entry.size, entry.mtimeMs, error, now, rows.first.read<int>('id')],
      );
      return;
    }
    await db.customStatement(
      "INSERT INTO files(source_id, path, size, mtime_ms, tag_hash, "
      "scan_state, scan_error, audio_json, fingerprint, last_seen_at) "
      "VALUES (?, ?, ?, ?, NULL, 'error', ?, NULL, NULL, ?)",
      [sourceId, path, entry.size, entry.mtimeMs, error, now],
    );
  }

  Future<int> _lastInsertId() async {
    final row = await db
        .customSelect('SELECT last_insert_rowid() AS id')
        .getSingle();
    return row.read<int>('id');
  }

  LibraryItem? _itemFromRow(FileRow row, int sourceId) {
    final audio = AudioProps.fromJson(_tryDecode(row.audioJson));
    final path = row.path;
    // 新库在 `fingerprint` 列存了标签快照，可直接还原完整标签；
    // 旧库无快照时退回仅凭文件名/音频属性的旧行为。
    final snapshot = _tryDecode(row.fingerprint);
    if (snapshot is Map) {
      return _itemFromSnapshot(
        sourceId: sourceId,
        fileId: row.id,
        path: path,
        snapshot: snapshot,
        audio: audio,
      );
    }
    return LibraryItem(
      originKind: kOriginKindFile,
      title: p.basenameWithoutExtension(path),
      fileSourceId: sourceId,
      fileId: row.id,
      filePath: path,
      audio: audio,
      qualityScore: audio?.qualityScore ?? 0,
    );
  }

  /// 由标签快照（`files.fingerprint` 解码后的 Map）重建 [LibraryItem]。
  ///
  /// 字段缺失时与 [_itemFromTag] 一致地回退（标题回退为文件名、歌手为空等），
  /// 以兼容旧库或手工写入的快照。
  LibraryItem _itemFromSnapshot({
    required int sourceId,
    required int fileId,
    required String path,
    required Map<dynamic, dynamic> snapshot,
    required AudioProps? audio,
  }) {
    String? stringOf(Object? value) => value is String ? value : null;
    final artists = _splitArtists(stringOf(snapshot['artist']));
    final titleRaw = stringOf(snapshot['title']);
    final title = (titleRaw ?? '').trim().isNotEmpty
        ? titleRaw!.trim()
        : p.basenameWithoutExtension(path);
    final genres = (stringOf(snapshot['genre']) ?? '')
        .split(RegExp(r'\s*[/,;]\s*'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    return LibraryItem(
      originKind: kOriginKindFile,
      title: title,
      artists: artists,
      album: _nonEmpty(stringOf(snapshot['album'])),
      albumArtist: _nonEmpty(stringOf(snapshot['albumArtist'])),
      genres: genres,
      year: _intOrNull(snapshot['year']),
      trackNo: _intOrNull(snapshot['trackNumber']),
      discNo: _intOrNull(snapshot['discNumber']),
      duration: audio?.durationMs == null
          ? null
          : Duration(milliseconds: audio!.durationMs!),
      artworkUrl: null,
      artworkHash: _nonEmpty(stringOf(snapshot['artworkHash'])),
      audio: audio,
      qualityScore: audio?.qualityScore ?? 0,
      fileSourceId: sourceId,
      fileId: fileId,
      filePath: path,
      embeddedLyric: _nonEmpty(stringOf(snapshot['lyrics'])),
    );
  }

  /// 生成可持久化的标签快照：只存封面 sha256，不存封面原始字节。
  static Map<String, Object?> _fingerprintMapOf(FileTagData tag) {
    final cover = tag.coverBytes;
    return {
      'version': 1,
      'title': tag.title,
      'artist': tag.artist,
      'album': tag.album,
      'albumArtist': tag.albumArtist,
      'year': tag.year,
      'genre': tag.genre,
      'trackNumber': tag.trackNumber,
      'discNumber': tag.discNumber,
      'lyrics': tag.lyrics,
      'artworkHash': cover != null && cover.isNotEmpty
          ? sha256.convert(cover).toString()
          : null,
    };
  }

  static String _fingerprintOf(FileTagData tag) =>
      jsonEncode(_fingerprintMapOf(tag));

  /// 判断 `fingerprint` 是否为可用的标签快照（旧库为空或不可解析时返回 false，
  /// 让该文件走重新读标签路径以补齐快照）。
  static bool _hasTagFingerprint(String? raw) {
    final decoded = _tryDecode(raw);
    return decoded is Map && decoded['version'] == 1;
  }

  LibraryItem _itemFromTag({
    required int sourceId,
    required int fileId,
    required String path,
    required FileTagData tag,
  }) {
    return _itemFromSnapshot(
      sourceId: sourceId,
      fileId: fileId,
      path: path,
      snapshot: _fingerprintMapOf(tag),
      audio: tag.audio,
    );
  }

  static String _tagHashOf(FileTagData tag) {
    final payload = jsonEncode({
      'title': tag.title,
      'artist': tag.artist,
      'album': tag.album,
      'albumArtist': tag.albumArtist,
      'year': tag.year,
      'genre': tag.genre,
      'trackNumber': tag.trackNumber,
      'discNumber': tag.discNumber,
      'lyrics': tag.lyrics,
      'cover': tag.coverBytes == null
          ? null
          : sha256.convert(tag.coverBytes!).toString(),
    });
    return sha256.convert(utf8.encode(payload)).toString();
  }

  static Future<String> _readCueText(FileSource source, String path) async {
    final result = await source.openRead(path);
    final builder = BytesBuilder(copy: false);
    await for (final chunk in result.stream) {
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _resolveCueAudioPath(String cuePath, String fileField) {
    final name = fileField.trim();
    if (name.isEmpty) return '';
    final normalized = name.replaceAll('\\', '/');
    if (normalized.startsWith('/')) return normalized.substring(1);
    final dir = p.posix.dirname(cuePath);
    if (dir == '.' || dir.isEmpty) return normalized;
    return p.posix.normalize(p.posix.join(dir, normalized));
  }

  static List<String> _splitArtists(String? raw) {
    final text = (raw ?? '').trim();
    if (text.isEmpty) return const <String>[];
    return [
      for (final part in text.split(RegExp(r'\s*(?:/|;|\u0000|、)\s*')))
        if (part.trim().isNotEmpty) part.trim(),
    ];
  }

  static String? _nonEmpty(String? value) {
    final text = (value ?? '').trim();
    return text.isEmpty ? null : text;
  }

  static int? _intOrNull(Object? value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse('$value'.trim());
  }

  static Object? _tryDecode(String? text) {
    if (text == null || text.isEmpty) return null;
    try {
      return jsonDecode(text);
    } catch (_) {
      return null;
    }
  }
}

/// 解析 CUE 文本：只取 `FILE`、`TITLE`、`PERFORMER`、`REM DATE` 与 `TRACK` 块。
class CueSheet {
  const CueSheet({
    required this.file,
    required this.title,
    required this.performer,
    required this.year,
    required this.tracks,
  });

  final String file;
  final String title;
  final String performer;
  final int? year;
  final List<CueTrack> tracks;
}

class CueTrack {
  const CueTrack({
    required this.index,
    required this.title,
    required this.performer,
    required this.album,
    required this.startMs,
  });

  final int index;
  final String title;
  final String performer;
  final String album;
  final int startMs;
}

/// 解析 CUE 文件。
CueSheet parseCueSheet(String raw) {
  var file = '';
  var albumTitle = '';
  var albumPerformer = '';
  int? year;
  final tracks = <CueTrack>[];
  var index = 0;
  var title = '';
  var performer = '';
  var startMs = 0;
  var inTrack = false;

  void flush() {
    if (!inTrack) return;
    tracks.add(
      CueTrack(
        index: index,
        title: title,
        performer: performer,
        album: albumTitle,
        startMs: startMs,
      ),
    );
  }

  for (final rawLine in const LineSplitter().convert(raw)) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final upper = line.toUpperCase();
    if (upper.startsWith('FILE ')) {
      // 兼容带引号（`FILE "track01.flac" WAVE`）与不带引号
      // （`FILE track01.flac WAVE`）两种写法：不带引号时只取第一个 token，
      // 不能把后面的文件类型（WAVE / MP3 等）并入文件名。
      final m = RegExp(r'^FILE\s+(?:"([^"]+)"|(\S+))').firstMatch(line);
      if (m != null) file = (m.group(1) ?? m.group(2) ?? '').trim();
      continue;
    }
    if (upper.startsWith('TRACK ')) {
      flush();
      inTrack = true;
      final m = RegExp(r'^TRACK\s+(\d+)').firstMatch(line);
      index = m == null ? 0 : int.tryParse(m.group(1)!) ?? 0;
      title = '';
      performer = '';
      startMs = 0;
      continue;
    }
    if (upper.startsWith('INDEX ')) {
      final m = RegExp(r'^INDEX\s+(\d+)\s+(\d+):(\d+)').firstMatch(line);
      if (m != null && m.group(1) == '01') {
        final min = int.tryParse(m.group(2)!) ?? 0;
        final sec = int.tryParse(m.group(3)!) ?? 0;
        startMs = (min * 60 + sec) * 1000;
      }
      continue;
    }
    if (upper.startsWith('REM DATE ')) {
      final m = RegExp(r'^REM\s+DATE\s+(\d{4})').firstMatch(line);
      if (m != null) year = int.tryParse(m.group(1)!);
      continue;
    }
    if (upper.startsWith('TITLE ')) {
      final m = RegExp(r'^TITLE\s+"?([^"]+)"?').firstMatch(line);
      final value = m?.group(1)?.trim() ?? '';
      if (inTrack) {
        title = value;
      } else {
        albumTitle = value;
      }
      continue;
    }
    if (upper.startsWith('PERFORMER ')) {
      final m = RegExp(r'^PERFORMER\s+"?([^"]+)"?').firstMatch(line);
      final value = m?.group(1)?.trim() ?? '';
      if (inTrack) {
        performer = value;
      } else {
        albumPerformer = value;
      }
    }
  }
  flush();
  return CueSheet(
    file: file,
    title: albumTitle,
    performer: albumPerformer,
    year: year,
    tracks: tracks,
  );
}

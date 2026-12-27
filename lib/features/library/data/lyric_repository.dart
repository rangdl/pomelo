import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import 'database.dart';

/// 歌词仓库：`lyrics` 表的读写与「每曲一条生效版本」的维护。
///
/// 设计要点（`docs/local-library-model-refactor.md` §3.5）：
/// - 同一曲目可保存多个版本，按 `(trackId, format, source, contentHash)`
///   唯一；重复写入同一内容只更新元信息、保持原 id；
/// - `isActive` 标记当前生效版本；写入时 `activate: true`（默认）会把该曲目
///   其它版本全部置为非生效；
/// - `contentHash` 为歌词正文的 SHA-256，用来判断内容是否变化。
class LyricRepository {
  LyricRepository(this._db);

  final LibraryDatabase _db;

  /// 仅用于承载按曲歌词偏移的占位歌词行来源。
  ///
  /// 曲目尚未保存歌词时也要能设置「仅本曲」偏移：插入一条空内容占位行，
  /// 等真实歌词保存并生效时由 [saveLyric] 沿用它的 offset_ms。
  static const String offsetPlaceholderSource = 'offset';

  /// 保存一版歌词，返回行 id（按唯一键 upsert，已存在时保持 id 不变）。
  ///
  /// - [activate] 为 true 时把该曲目其它歌词行 `isActive` 置为 false；
  ///   为 false 时不动其它行，新建行本身也不生效（已有行保持原状态）。
  Future<int> saveLyric(
    int trackId, {
    required String format,
    required String content,
    required String source,
    int offsetMs = 0,
    double confidence = 1.0,
    bool activate = true,
  }) async {
    final contentHash = sha256.convert(utf8.encode(content)).toString();
    return _db.transaction(() async {
      // 只有按曲偏移占位行在生效、且本次没有显式指定偏移时，才把占位行
      // 的偏移沿用到真实歌词行：否则用户设过的「仅本曲」偏移会在歌词
      // 入库/备份恢复后悄悄丢失。
      final previousActive = activate ? await activeLyric(trackId) : null;
      final effectiveOffsetMs =
          offsetMs == 0 &&
              previousActive != null &&
              previousActive.source == offsetPlaceholderSource &&
              previousActive.content.isEmpty
          ? previousActive.offsetMs
          : offsetMs;
      final existing =
          await (_db.select(_db.lyrics)..where(
                (l) =>
                    l.trackId.equals(trackId) &
                    l.format.equals(format) &
                    l.source.equals(source) &
                    l.contentHash.equals(contentHash),
              ))
              .getSingleOrNull();
      final now = DateTime.now().millisecondsSinceEpoch;
      final int id;
      if (existing != null) {
        id = existing.id;
        await (_db.update(_db.lyrics)..where((l) => l.id.equals(id))).write(
          LyricsCompanion(
            offsetMs: Value(effectiveOffsetMs),
            confidence: Value(confidence),
            isActive: activate ? const Value(true) : const Value.absent(),
          ),
        );
      } else {
        id = await _db
            .into(_db.lyrics)
            .insert(
              LyricsCompanion.insert(
                trackId: trackId,
                format: format,
                content: content,
                contentHash: contentHash,
                source: source,
                offsetMs: Value(effectiveOffsetMs),
                confidence: Value(confidence),
                isActive: Value(activate),
                createdAt: now,
              ),
            );
      }
      if (activate) {
        await (_db.update(_db.lyrics)
              ..where((l) => l.trackId.equals(trackId) & l.id.equals(id).not()))
            .write(const LyricsCompanion(isActive: Value(false)));
      }
      return id;
    });
  }

  /// 读取曲目当前生效的歌词版本；没有则返回 null。
  Future<LyricRow?> activeLyric(int trackId) async {
    return (_db.select(_db.lyrics)
          ..where((l) => l.trackId.equals(trackId) & l.isActive.equals(true))
          ..orderBy([(l) => OrderingTerm.desc(l.id)])
          ..limit(1))
        .getSingleOrNull();
  }

  /// 列出曲目保存过的全部歌词版本（按 id 升序）。
  Future<List<LyricRow>> listLyrics(int trackId) async {
    return (_db.select(_db.lyrics)
          ..where((l) => l.trackId.equals(trackId))
          ..orderBy([(l) => OrderingTerm.asc(l.id)]))
        .get();
  }

  /// 切换曲目的生效版本：其它行置为 false，[lyricId] 置为 true。
  ///
  /// [lyricId] 不存在或不属于 [trackId] 时抛 [StateError]，避免把整首曲目
  /// 的生效版本清空后才发现目标不存在。
  Future<void> setActive(int trackId, int lyricId) async {
    await _db.transaction(() async {
      final target =
          await (_db.select(
                _db.lyrics,
              )..where((l) => l.id.equals(lyricId) & l.trackId.equals(trackId)))
              .getSingleOrNull();
      if (target == null) {
        throw StateError('歌词版本不存在或不属于该曲目：$lyricId / $trackId');
      }
      await (_db.update(_db.lyrics)..where((l) => l.trackId.equals(trackId)))
          .write(const LyricsCompanion(isActive: Value(false)));
      await (_db.update(_db.lyrics)..where((l) => l.id.equals(lyricId))).write(
        const LyricsCompanion(isActive: Value(true)),
      );
    });
  }

  /// 删除一条歌词版本。
  Future<void> deleteLyric(int id) async {
    await (_db.delete(_db.lyrics)..where((l) => l.id.equals(id))).go();
  }

  // ---- 按曲歌词偏移 ----

  /// 曲目当前生效歌词的偏移（毫秒）；没有生效歌词行时返回 0。
  Future<int> activeOffsetMs(int trackId) async =>
      (await activeLyric(trackId))?.offsetMs ?? 0;

  /// 按曲保存歌词偏移到 `lyrics.offset_ms`。
  ///
  /// 有生效歌词行时更新该行；没有时插入一条空内容占位行承载偏移，
  /// 保证任何已入库曲目都能保存「仅本曲」偏移。
  Future<void> setActiveOffsetMs(int trackId, int offsetMs) async {
    final active = await activeLyric(trackId);
    if (active != null) {
      await (_db.update(_db.lyrics)..where((l) => l.id.equals(active.id)))
          .write(LyricsCompanion(offsetMs: Value(offsetMs)));
      return;
    }
    await saveLyric(
      trackId,
      format: 'lrc',
      content: '',
      source: offsetPlaceholderSource,
      offsetMs: offsetMs,
      confidence: 0,
    );
  }
}

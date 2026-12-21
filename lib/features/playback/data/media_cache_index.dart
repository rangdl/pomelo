/// 音频 / 封面缓存的访问索引（LRU）。
///
/// 之前清理上限靠扫描目录 + `File.lastModified()`：读盘命中不会更新 mtime，
/// 所以「最近常听但很久没写入」的歌会被当成旧文件淘汰；每次清理还要遍历
/// 整个目录并 stat 每个文件。这里用一份 JSON 索引记录每项的字节数与最近
/// 访问时间，命中时更新内存并防抖落盘，清理时直接按索引排序删除。
///
/// 索引损坏或缺失时调用方应回退到目录扫描，不能因为索引文件坏了导致缓存
/// 清理失效。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../shared/logging/app_logger.dart';

/// 一条缓存记录的索引信息。
class MediaCacheEntry {
  const MediaCacheEntry({
    required this.sizeBytes,
    required this.lastAccessedMs,
    required this.kind,
    this.durationMs,
  });

  final int sizeBytes;
  final int lastAccessedMs;

  /// `audio` / `cover`。
  final String kind;

  /// 音频容器解析出的时长（毫秒）；未探测到或旧索引缺失时为 null。
  final int? durationMs;

  Map<String, dynamic> toJson() => {
    'sizeBytes': sizeBytes,
    'lastAccessedMs': lastAccessedMs,
    'kind': kind,
    if (durationMs != null) 'durationMs': durationMs,
  };

  static MediaCacheEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final size = raw['sizeBytes'];
    final at = raw['lastAccessedMs'];
    final kind = raw['kind'];
    if (size is! num || at is! num) return null;
    final duration = raw['durationMs'];
    return MediaCacheEntry(
      sizeBytes: size.round(),
      lastAccessedMs: at.round(),
      kind: kind is String && kind.isNotEmpty ? kind : 'audio',
      durationMs: duration is num && duration > 0 ? duration.round() : null,
    );
  }
}

/// 缓存访问索引：`cacheId -> MediaCacheEntry`。
///
/// 所有方法都是纯内存操作，落盘走 [scheduleFlush] / [flushNow]，与
/// `MediaLinkCache` 的 2s 防抖模式一致。调用方负责传入文件路径与当前时间，
/// 便于单测。
class MediaCacheIndex {
  MediaCacheIndex(this._file);

  final File _file;
  final Map<String, MediaCacheEntry> _entries = {};
  Timer? _flushTimer;
  bool _dirty = false;

  static Future<MediaCacheIndex> open(File file) async {
    final index = MediaCacheIndex(file);
    await index._load();
    return index;
  }

  Future<void> _load() async {
    try {
      if (!await _file.exists()) return;
      final decoded = jsonDecode(await _file.readAsString());
      if (decoded is! Map) return;
      decoded.forEach((key, value) {
        final entry = MediaCacheEntry.fromJson(value);
        if (entry != null) _entries['$key'] = entry;
      });
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '读取媒体缓存索引失败，将回退目录扫描',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      _entries.clear();
    }
  }

  int get count => _entries.length;

  MediaCacheEntry? entry(String cacheId) => _entries[cacheId];

  /// 取某条缓存解析出的音频时长；未记录或旧索引缺失时返回 null。
  Duration? durationOf(String cacheId) {
    final ms = _entries[cacheId]?.durationMs;
    if (ms == null || ms <= 0) return null;
    return Duration(milliseconds: ms);
  }

  Iterable<MapEntry<String, MediaCacheEntry>> get entries => _entries.entries;

  int totalBytes({String? kind}) {
    var total = 0;
    for (final e in _entries.values) {
      if (kind == null || e.kind == kind) total += e.sizeBytes;
    }
    return total;
  }

  /// 记录一次访问（命中或写入归档），更新大小与最近访问时间。
  ///
  /// [durationMs] 非空且为正时写入音频时长；不传（或非法）时保留已有条目的
  /// 时长，避免读盘命中把归档时解析出的时长覆盖丢。确实需要清空时长时显式
  /// 传 `clearDuration: true`（例如缓存文件被替换成另一份内容）。
  void touch(
    String cacheId, {
    required int sizeBytes,
    required String kind,
    DateTime? now,
    int? durationMs,
    bool clearDuration = false,
  }) {
    final at = (now ?? DateTime.now()).millisecondsSinceEpoch;
    final previous = _entries[cacheId];
    final int? nextDuration;
    if (clearDuration) {
      nextDuration = null;
    } else if (durationMs != null && durationMs > 0) {
      nextDuration = durationMs;
    } else {
      nextDuration = previous?.durationMs;
    }
    _entries[cacheId] = MediaCacheEntry(
      sizeBytes: sizeBytes,
      lastAccessedMs: at,
      kind: kind,
      durationMs: nextDuration,
    );
    _dirty = true;
    scheduleFlush();
  }

  void remove(String cacheId) {
    if (_entries.remove(cacheId) == null) return;
    _dirty = true;
    scheduleFlush();
  }

  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    _dirty = true;
    scheduleFlush();
  }

  /// 按 LRU（最久未访问在前）给出应淘汰的条目，直到总量不超过 [targetBytes]。
  ///
  /// 返回 `cacheId` 列表；调用方负责删除文件并调用 [remove]。
  List<String> victimsToFit(int targetBytes) {
    final sorted = _entries.entries.toList()
      ..sort(
        (a, b) => a.value.lastAccessedMs.compareTo(b.value.lastAccessedMs),
      );
    var total = sorted.fold<int>(0, (n, e) => n + e.value.sizeBytes);
    final victims = <String>[];
    for (final e in sorted) {
      if (total <= targetBytes) break;
      victims.add(e.key);
      total -= e.value.sizeBytes;
    }
    return victims;
  }

  void scheduleFlush() {
    if (_flushTimer != null) return;
    _flushTimer = Timer(const Duration(seconds: 2), () {
      _flushTimer = null;
      unawaited(flushNow());
    });
  }

  Future<void> flushNow() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (!_dirty) return;
    _dirty = false;
    try {
      final payload = <String, dynamic>{
        for (final e in _entries.entries) e.key: e.value.toJson(),
      };
      await _file.parent.create(recursive: true);
      final tmp = File('${_file.path}.tmp');
      await tmp.writeAsString(jsonEncode(payload), flush: true);
      await tmp.rename(_file.path);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.storage,
        '保存媒体缓存索引失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
    }
  }

  void dispose() {
    _flushTimer?.cancel();
    _flushTimer = null;
  }
}

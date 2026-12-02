import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../../shared/models/track.dart';
import '../../../shared/storage/json_file_store.dart';
import '../../plugins/compat/track_adapter.dart';

/// 本地音乐库：收藏与播放历史（各存一个 JSON 文件）。
///
/// 只存轻量元信息（宿主 [Track] 的展示字段与插件原始条目），不存解析出的
/// 直链（直链有时效，播放时重新解析）。
class LibraryStore {
  LibraryStore._(this._historyStore, this._favoritesStore);

  final JsonFileStore _historyStore;
  final JsonFileStore _favoritesStore;

  /// 「读 → 改 → 写」的互斥队列，每个文件一条。
  ///
  /// [JsonFileStore] 只保证**写入**串行；读取不在队列内。两个并发
  /// `toggleFavorite` 会各自读到同一份旧列表，后写的那次覆盖先写的，
  /// 表现为「同时收藏好几首，最后只剩一首」。这里把整个读改写过程
  /// 串起来，读也进入临界区。
  final Map<String, Future<void>> _locks = {};

  Future<T> _serialized<T>(String key, Future<T> Function() body) {
    final previous = _locks[key] ?? Future<void>.value();
    final completer = Completer<T>();
    _locks[key] = previous.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  static const _historyMax = 200;

  /// 当前落盘格式版本；旧文件是裸数组（插件形状 Map），读取时迁移。
  static const int schemaVersion = 2;

  static Future<LibraryStore> open() async {
    final dir = await getApplicationSupportDirectory();
    final base = dir.path;
    return LibraryStore._(
      JsonFileStore(File('$base${Platform.pathSeparator}history.json')),
      JsonFileStore(File('$base${Platform.pathSeparator}favorites.json')),
    );
  }

  Future<List<Track>> _readList(JsonFileStore store) async {
    final raw = await store.read();
    final List<dynamic>? entries;
    if (raw is List) {
      entries = raw;
    } else if (raw is Map && raw['items'] is List) {
      entries = raw['items'] as List;
    } else {
      entries = null;
    }
    if (entries == null) return [];
    return [
      for (final entry in entries.whereType<Map>())
        trackFromStored(<String, dynamic>{
          for (final e in entry.entries) '${e.key}': e.value,
        }),
    ];
  }

  Future<void> _writeList(JsonFileStore store, List<Track> list) async {
    await store.write({
      'schemaVersion': schemaVersion,
      'items': [for (final track in list) trackToJson(track)],
    });
  }

  // ---- 历史 ----

  Future<List<Track>> loadHistory() => _readList(_historyStore);

  /// 记录一次播放（去重：同一首挪到最前；最多保留 [_historyMax] 条）。
  Future<List<Track>> pushHistory(Track track) =>
      _serialized('history', () async {
        final list = await _readList(_historyStore);
        final key = _key(track);
        list.removeWhere((e) => _key(e) == key);
        list.insert(0, track);
        final trimmed = list.take(_historyMax).toList();
        await _writeList(_historyStore, trimmed);
        return trimmed;
      });

  Future<List<Track>> clearHistory() => _serialized('history', () async {
    await _writeList(_historyStore, []);
    return <Track>[];
  });

  // ---- 收藏 ----

  Future<List<Track>> loadFavorites() => _readList(_favoritesStore);

  Future<List<Track>> clearFavorites() => _serialized('favorites', () async {
    await _writeList(_favoritesStore, []);
    return <Track>[];
  });

  /// 批量收藏（已存在的不重复添加），返回最新列表。
  Future<List<Track>> addFavorites(Iterable<Track> items) =>
      _serialized('favorites', () async {
        final list = await _readList(_favoritesStore);
        final keys = list.map(_key).toSet();
        // 倒序插入，保证批量收藏后列表顺序与传入顺序一致。
        for (final track in items.toList().reversed) {
          if (keys.add(_key(track))) {
            list.insert(0, track);
          }
        }
        await _writeList(_favoritesStore, list);
        return list;
      });

  Future<bool> isFavorite(Track track) async {
    final list = await loadFavorites();
    final key = _key(track);
    return list.any((e) => _key(e) == key);
  }

  /// 切换收藏状态，返回切换后是否已收藏。
  Future<bool> toggleFavorite(Track track) =>
      _serialized('favorites', () async {
        final list = await _readList(_favoritesStore);
        final key = _key(track);
        final existed = list.any((e) => _key(e) == key);
        if (existed) {
          list.removeWhere((e) => _key(e) == key);
        } else {
          list.insert(0, track);
        }
        await _writeList(_favoritesStore, list);
        return !existed;
      });

  static String _key(Track track) {
    final identity = track.identity;
    if (identity != null && identity.isNotEmpty) return identity;
    return '${track.pluginId ?? ''}:${track.id.isNotEmpty ? track.id : track.title}';
  }
}

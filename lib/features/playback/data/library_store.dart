import 'dart:async';

import '../../../shared/models/track.dart';
import '../../library/data/track_library_repository.dart';

/// 收藏 / 历史的门面。
///
/// 接口与旧的 `LibraryStore` 保持一致，但底层是 SQLite 的
/// [TrackLibraryRepository]。这样 UI 与播放层不需要知道存储实现换了。
///
/// 与旧实现的差别：入库会走完整的匹配流程（精确 / 规则 / 打分），
/// 同一首歌从两个插件收藏只会得到一条 Track，来源挂在它下面。
class LibraryStore {
  LibraryStore(this._repo);

  final TrackLibraryRepository _repo;

  /// 「读 → 改 → 写」的互斥队列。
  ///
  /// SQLite 自带事务，这里的锁只用于把「先查后写」的时序串起来，
  /// 避免两次并发收藏都读到「尚未收藏」然后各写一次。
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

  Future<List<Track>> loadHistory() => _repo.loadLibrary('history');

  Future<List<Track>> pushHistory(Track track) =>
      _serialized('history', () async {
        await _repo.save(track, kind: 'history');
        return _repo.loadLibrary('history');
      });

  Future<List<Track>> clearHistory() => _serialized('history', () async {
    await _repo.clearLibrary('history');
    return <Track>[];
  });

  Future<List<Track>> loadFavorites() => _repo.loadLibrary('favorite');

  Future<List<Track>> clearFavorites() => _serialized('favorites', () async {
    await _repo.clearLibrary('favorite');
    return <Track>[];
  });

  Future<List<Track>> addFavorites(Iterable<Track> items) =>
      _serialized('favorites', () async {
        final before = (await _repo.loadLibrary('favorite')).length;
        for (final track in items) {
          await _repo.save(track, kind: 'favorite');
        }
        final list = await _repo.loadLibrary('favorite');
        return list.length == before ? list : list;
      });

  Future<bool> isFavorite(Track track) async {
    final list = await loadFavorites();
    final key = _key(track);
    return list.any((e) => _key(e) == key);
  }

  Future<bool> toggleFavorite(Track track) =>
      _serialized('favorites', () async {
        final list = await _repo.loadLibrary('favorite');
        final key = _key(track);
        final existing = list.where((e) => _key(e) == key).firstOrNull;
        if (existing != null) {
          await _repo.removeLibraryEntry('favorite', int.parse(existing.id));
          return false;
        }
        await _repo.save(track, kind: 'favorite');
        return true;
      });

  static String _key(Track track) {
    final identity = track.identity;
    if (identity.isNotEmpty) return identity;
    return '${track.pluginId ?? ''}:${track.id.isNotEmpty ? track.id : track.title}';
  }
}

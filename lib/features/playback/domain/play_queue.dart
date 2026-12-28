import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/models/track.dart';
import 'playback_snapshot.dart';

/// 播放队列。
class PlayQueue extends Notifier<List<Track>> {
  @override
  List<Track> build() {
    // 恢复上次的队列（不含自动播放）。
    final snap = ref.watch(playbackSnapshotInitializerProvider);
    if (snap != null && snap.queue.isNotEmpty) {
      _index = snap.index;
      return List.unmodifiable(snap.queue);
    }
    return const [];
  }

  /// 用媒体库实体替换队列项（入队关联 / 播放入库后回写）。
  ///
  /// [matches] 判断队列里哪一项需要替换；匹配项保留原位置，当前索引不变。
  void replaceWhere(
    bool Function(Track item) matches,
    Track Function(Track item) update,
  ) {
    var changed = false;
    final list = [
      for (final item in state)
        if (matches(item))
          () {
            changed = true;
            return update(item);
          }()
        else
          item,
    ];
    if (changed) state = List.unmodifiable(list);
  }

  /// 替换整个队列并定位到 [index]。
  void setAll(List<Track> items, {int index = 0}) {
    state = List.unmodifiable(items);
    _index = index.clamp(0, items.isEmpty ? 0 : items.length - 1);
  }

  int _index = 0;
  int get index => _index;

  Track? get current => (state.isEmpty || _index < 0 || _index >= state.length)
      ? null
      : state[_index];

  void jumpTo(int index) {
    if (state.isEmpty) return;
    _index = index.clamp(0, state.length - 1);
    // state 引用不变不会触发监听，故复制一份列表
    state = List.unmodifiable(state);
  }

  /// 删除指定位置的曲目。删除后修正当前索引，返回「新的当前索引」以便上层
  /// 决定是否需要切换当前播放。
  int removeAt(int index) {
    if (state.isEmpty || index < 0 || index >= state.length) return _index;
    final list = List<Track>.from(state)..removeAt(index);
    if (index < _index) {
      _index -= 1;
    } else if (index == _index && _index >= list.length) {
      _index = list.isEmpty ? 0 : list.length - 1;
    }
    state = List.unmodifiable(list);
    return _index;
  }

  void clear() {
    state = const [];
    _index = 0;
  }

  /// 追加到队列末尾（不打断当前播放）。
  void appendAll(List<Track> items) {
    if (items.isEmpty) return;
    if (state.isEmpty) {
      setAll(items);
      return;
    }
    state = List.unmodifiable([...state, ...items]);
  }

  /// 插入到当前曲目之后（「下一首播放」）。
  void insertNext(List<Track> items) {
    if (items.isEmpty) return;
    if (state.isEmpty) {
      setAll(items);
      return;
    }
    final list = List<Track>.from(state);
    final at = (_index + 1).clamp(0, list.length);
    list.insertAll(at, items);
    state = List.unmodifiable(list);
  }

  /// 拖动重排：把 [from] 移到 [to]，并保持「当前播放曲目」不变。
  void move(int from, int to) {
    if (from == to || from < 0 || from >= state.length) return;
    final list = List<Track>.from(state);
    final item = list.removeAt(from);
    final target = to.clamp(0, list.length);
    list.insert(target, item);
    if (_index == from) {
      _index = target;
    } else if (from < _index && target >= _index) {
      _index -= 1;
    } else if (from > _index && target <= _index) {
      _index += 1;
    }
    state = List.unmodifiable(list);
  }

  /// 随机打乱队列，仍指向原来正在播放的那一首。
  void shuffle() {
    if (state.length <= 1) return;
    final playing = current;
    final list = List<Track>.from(state)..shuffle(Random());
    state = List.unmodifiable(list);
    if (playing != null) {
      final key = _key(playing);
      final i = list.indexWhere((e) => _key(e) == key);
      if (i >= 0) _index = i;
    }
  }

  static String _key(Track track) {
    final identity = track.identity;
    if (identity.isNotEmpty) return identity;
    return '${track.pluginId ?? ''}:${track.id ?? track.title}';
  }
}

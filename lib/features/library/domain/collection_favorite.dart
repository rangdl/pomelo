import '../../../shared/models/media_item.dart';
import '../../plugins/compat/media_adapter.dart' show mediaItemRawSnapshot;

/// 收藏的集合类条目类型：歌单 / 专辑 / 歌手。
enum CollectionFavoriteKind {
  playlist('歌单', 'playlist'),
  album('专辑', 'album'),
  artist('歌手', 'artist');

  const CollectionFavoriteKind(this.label, this.key);

  /// 界面展示用的中文标签。
  final String label;

  /// 持久化用的稳定键。
  final String key;

  static CollectionFavoriteKind? fromKey(String? key) {
    for (final kind in values) {
      if (kind.key == key) return kind;
    }
    return null;
  }
}

/// 独立于曲目收藏的集合条目收藏模型。
///
/// 只保存条目身份（[id]）、类型（[kind]）、标题与封面引用（[cover]），
/// 外加一份重新打开详情所需的最小引用 [ref]（本地数字 id / 插件原始条目）。
/// 曲目收藏仍走 `track_user_state.loved`，两套模型互不混用。
class CollectionFavorite {
  const CollectionFavorite({
    required this.id,
    required this.kind,
    required this.title,
    this.cover = '',
    this.ref = const <String, Object?>{},
    required this.createdAt,
  });

  /// 本地库条目：`local:<kind>:<数字 id>`。
  factory CollectionFavorite.local({
    required CollectionFavoriteKind kind,
    required int localId,
    required String title,
    String cover = '',
    String subtitle = '',
    int? createdAt,
  }) {
    return CollectionFavorite(
      id: 'local:${kind.key}:$localId',
      kind: kind,
      title: title,
      cover: cover,
      ref: {
        'localId': localId,
        if (subtitle.trim().isNotEmpty) 'subtitle': subtitle.trim(),
      },
      createdAt: createdAt ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 插件条目：`plugin:<pluginId>:<kind>:<条目 id>`。
  ///
  /// [MediaItem] 的原始引用只作为不透明快照原样保存（经 compat 层取出），
  /// 用于再次进入详情时还原插件条目；宿主不解读其内容。
  factory CollectionFavorite.fromMediaItem({
    required CollectionFavoriteKind kind,
    required MediaItem item,
    int? createdAt,
  }) {
    final pluginId = item.pluginId ?? '';
    final itemId = item.id.isEmpty ? item.title : item.id;
    return CollectionFavorite(
      id: 'plugin:$pluginId:${kind.key}:$itemId',
      kind: kind,
      title: item.title.isEmpty ? kind.label : item.title,
      cover: item.artwork,
      ref: {
        'pluginId': pluginId,
        'itemId': item.id,
        'raw': mediaItemRawSnapshot(item),
        if (item.description.isNotEmpty) 'description': item.description,
      },
      createdAt: createdAt ?? DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 全局唯一标识（同时作为收藏表的自然主键）。
  final String id;

  final CollectionFavoriteKind kind;

  /// 条目标题。
  final String title;

  /// 封面引用（URL 或本地路径）；空串表示无封面。
  final String cover;

  /// 重新打开详情所需的最小引用；未知字段忽略。
  final Map<String, Object?> ref;

  /// 收藏时间（毫秒时间戳）。
  final int createdAt;

  /// 是否来自插件（否则为本地库条目）。
  bool get isPlugin => id.startsWith('plugin:');

  /// 本地条目的数字 id；插件条目或无引用时为 null。
  int? get localId {
    final value = ref['localId'];
    return value is num ? value.toInt() : null;
  }

  /// 本地条目的副标题（如「12 首」）。
  String get subtitle {
    final value = ref['subtitle'];
    return value is String ? value : '';
  }

  /// 插件 id（本地条目为空串）。
  String get pluginId {
    final value = ref['pluginId'];
    return value is String ? value : '';
  }

  /// 插件条目 id。
  String get itemId {
    final value = ref['itemId'];
    return value is String ? value : '';
  }

  /// 插件条目展示用副标题。
  String get description {
    final value = ref['description'];
    return value is String ? value : '';
  }

  /// 插件原始条目副本（只用于原样还原给兼容层）。
  Map<String, Object?> get pluginRaw {
    final value = ref['raw'];
    if (value is Map) {
      return {for (final entry in value.entries) '${entry.key}': entry.value};
    }
    return const <String, Object?>{};
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CollectionFavorite &&
          other.id == id &&
          other.kind == kind &&
          other.title == title &&
          other.cover == cover &&
          other.createdAt == createdAt;

  @override
  int get hashCode => Object.hash(id, kind, title, cover, createdAt);
}

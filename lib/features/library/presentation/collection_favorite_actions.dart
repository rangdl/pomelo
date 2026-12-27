import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../shared/models/media_item.dart';
import '../../../shared/widgets/top_toast.dart';
import '../data/database.dart';
import '../domain/collection_favorite.dart';
import 'local_collection_screen.dart';

/// 由本地歌单行构造条目收藏（收藏时间由调用方 / 切换时生成）。
CollectionFavorite localPlaylistFavorite(PlaylistRow playlist) {
  return CollectionFavorite.local(
    kind: CollectionFavoriteKind.playlist,
    localId: playlist.id,
    title: playlist.name.isEmpty ? '未命名歌单' : playlist.name,
    subtitle: playlist.kind == 'smart' ? '智能歌单' : '本地歌单',
  );
}

/// 由本地合集详情入参构造条目收藏（流派不支持收藏，返回 null）。
CollectionFavorite? localCollectionFavorite(LocalCollectionArgs args) {
  final kind = switch (args.kind) {
    LocalCollectionKind.album => CollectionFavoriteKind.album,
    LocalCollectionKind.artist => CollectionFavoriteKind.artist,
    LocalCollectionKind.genre => null,
  };
  if (kind == null) return null;
  return CollectionFavorite.local(
    kind: kind,
    localId: args.id,
    title: args.title.isEmpty ? kind.label : args.title,
    cover: args.coverUrl,
    subtitle: args.subtitle,
  );
}

/// 点开收藏列表里的条目：按来源分流到本地详情或插件详情页。
void openCollectionFavorite(BuildContext context, CollectionFavorite favorite) {
  if (favorite.isPlugin) {
    final item = _pluginItemOf(favorite);
    final path = switch (favorite.kind) {
      CollectionFavoriteKind.playlist => '/sheet',
      CollectionFavoriteKind.album => '/album',
      CollectionFavoriteKind.artist => '/artist',
    };
    context.push(path, extra: item);
    return;
  }
  final localId = favorite.localId;
  if (localId == null) {
    TopToast.error('该收藏项缺少本地引用，无法打开');
    return;
  }
  switch (favorite.kind) {
    case CollectionFavoriteKind.playlist:
      context.push('/playlist-detail', extra: localId);
    case CollectionFavoriteKind.album:
      context.push(
        '/local-album',
        extra: LocalCollectionArgs(
          kind: LocalCollectionKind.album,
          id: localId,
          title: favorite.title,
          subtitle: favorite.subtitle,
          coverUrl: favorite.cover,
        ),
      );
    case CollectionFavoriteKind.artist:
      context.push(
        '/local-artist',
        extra: LocalCollectionArgs(
          kind: LocalCollectionKind.artist,
          id: localId,
          title: favorite.title,
          subtitle: favorite.subtitle,
          coverUrl: favorite.cover,
        ),
      );
  }
}

MediaItem _pluginItemOf(CollectionFavorite favorite) {
  final pluginId = favorite.pluginId.isEmpty ? null : favorite.pluginId;
  final raw = favorite.pluginRaw;
  return switch (favorite.kind) {
    CollectionFavoriteKind.playlist => SheetItem(
      id: favorite.itemId,
      title: favorite.title,
      artwork: favorite.cover,
      description: favorite.description,
      pluginId: pluginId,
      raw: raw,
    ),
    CollectionFavoriteKind.album => AlbumItem(
      id: favorite.itemId,
      title: favorite.title,
      artwork: favorite.cover,
      description: favorite.description,
      pluginId: pluginId,
      raw: raw,
    ),
    CollectionFavoriteKind.artist => ArtistItem(
      id: favorite.itemId,
      title: favorite.title,
      artwork: favorite.cover,
      description: favorite.description,
      pluginId: pluginId,
      raw: raw,
    ),
  };
}

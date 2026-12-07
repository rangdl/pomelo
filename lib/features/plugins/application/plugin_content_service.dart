import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show consolidateHttpClientResponseBytes;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/comment.dart';
import '../../../shared/models/lyric_doc.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../compat/lyric_adapter.dart';
import '../domain/plugin_record.dart';
import '../presentation/plugin_providers.dart';

/// 向插件索取内容：歌词、单曲详情、评论、分享链接导入、歌单/专辑/歌手。
///
/// 从 `PlayerActions` 拆出。这些操作与「播放」无关——它们只负责把请求
/// 转给插件运行时并把结果归一成宿主模型，任何页面都可以单独用它们。
///
/// 依赖方向因此变成 plugins ← playback：播放层可以调用内容服务，
/// 而 plugins 的页面不再需要 import playback 的应用层。
class PluginContentService {
  PluginContentService(this._ref);

  final Ref _ref;

  /// 歌词缓存（曲目 id → 歌词，null 表示「确认无歌词」避免重复拉取）。
  final Map<String, LyricDoc?> _lyricCache = {};

  /// 获取歌词（原文 + 翻译）。
  ///
  /// 顺序与 MusicFree 官方一致：**条目自带歌词** → 来源插件的 `getLyric` →
  /// 按音源 key 找其它声明了 `getLyric` 的插件兜底。拿不到返回 null。
  Future<LyricDoc?> fetchLyric(Track item) async {
    final cacheKey =
        '${item.pluginId ?? ''}:${item.id.isNotEmpty ? item.id : item.title}';
    if (_lyricCache.containsKey(cacheKey)) return _lyricCache[cacheKey];

    // 条目自带的歌词优先（歌词搜索类型在搜索阶段就带回了歌词）。
    final embedded = embeddedLyricOfTrack(item);
    if (embedded != null && !embedded.isEmpty) {
      final materialized = await _materializeLyric(embedded);
      _lyricCache[cacheKey] = materialized;
      return materialized;
    }

    final repo = await _ref.read(pluginRepositoryProvider.future);
    final ownerId = item.pluginId;
    final sourceKey = item.sourceKey;

    final candidates = <PluginRecord>[];
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
    if (owner != null &&
        owner.enabled &&
        owner.supportedMethods.contains('getLyric')) {
      candidates.add(owner);
    }
    if (sourceKey != null) {
      for (final p in repo.plugins) {
        if (p.id == ownerId || !p.enabled) continue;
        if (!p.supportedMethods.contains('getLyric')) continue;
        if (!p.sourceKeys.contains(sourceKey)) continue;
        candidates.add(p);
      }
    }

    // 只有「所有候选都正常返回空」才算确认无歌词。
    // 若中途有插件抛异常（超时、引擎被杀、网络抖动），不能写负缓存：
    // 否则这次失败会被记成「这首歌没有歌词」，本会话内再也不会重试。
    var hadError = false;
    for (final plugin in candidates) {
      try {
        final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
        final doc = await rt.getLyric(
          item,
          sourceKey: sourceKey,
          timeout: const Duration(seconds: 30),
        );
        if (doc != null && !doc.isEmpty) {
          final materialized = await _materializeLyric(doc);
          if (materialized != null) {
            _lyricCache[cacheKey] = materialized;
            return materialized;
          }
        }
      } catch (e) {
        hadError = true;
        AppLogger.instance.warn(
          LogModule.lyric,
          '插件获取歌词失败',
          fields: {'plugin': plugin.id, 'kind': describeError(e)},
          exception: e,
        );
      }
    }

    // 失败不写负缓存：下次播放会再试一次。
    if (!hadError) _lyricCache[cacheKey] = null;
    return null;
  }

  /// 单曲详情（来源插件实现了 getMusicInfo 才有值）。
  Future<Track?> fetchMusicInfo(Track item) async {
    final plugin = await _ownerPlugin(item);
    if (plugin == null || !plugin.supportedMethods.contains('getMusicInfo')) {
      return null;
    }
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      return await rt.getMusicInfo(item);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '获取歌曲详情失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return null;
    }
  }

  /// 评论列表（来源插件实现了 getMusicComments 才有值）。
  ///
  /// `isEnd` 透传插件的分页信号，避免用「这一页是空的」来猜结束
  /// （部分平台的空页也可能还有下一页）。
  Future<({List<Comment> data, bool isEnd})> fetchMusicComments(
    Track item, {
    int page = 1,
    String sort = 'hot',
  }) async {
    const empty = (data: <Comment>[], isEnd: true);
    final plugin = await _ownerPlugin(item);
    if (plugin == null ||
        !plugin.supportedMethods.contains('getMusicComments')) {
      return empty;
    }
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      return await rt.getMusicComments(item, page: page, sort: sort);
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '获取评论失败',
        fields: {'kind': describeError(e)},
        exception: e,
      );
      return empty;
    }
  }

  /// 导入分享链接（歌单/单曲），依次尝试支持导入的插件。
  ///
  /// 返回带来源信息的曲目列表；没有插件能处理时返回空列表。
  Future<List<Track>> importShared(String url) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    for (final plugin in repo.enabledPlugins) {
      final canSheet = plugin.supportedMethods.contains('importMusicSheet');
      final canItem = plugin.supportedMethods.contains('importMusicItem');
      if (!canSheet && !canItem) continue;
      try {
        final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
        if (canSheet) {
          final tracks = await rt.importMusicSheet(url);
          if (tracks.isNotEmpty) return tracks;
        }
        if (canItem) {
          final track = await rt.importMusicItem(url);
          if (track != null) return [track];
        }
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.plugin,
          '导入分享链接失败',
          fields: {'plugin': plugin.id, 'kind': describeError(e)},
          exception: e,
        );
      }
    }
    return const [];
  }

  /// 推荐歌单标签。
  Future<List<MediaItem>> fetchRecommendSheetTags(PluginRecord plugin) async {
    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      return await rt.getRecommendSheetTags();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.plugin,
        '获取推荐歌单标签失败',
        fields: {'plugin': plugin.id, 'kind': describeError(e)},
        exception: e,
      );
      return const [];
    }
  }

  /// 按标签分页获取推荐歌单。
  Future<({List<MediaItem> data, bool isEnd})> fetchRecommendSheets(
    PluginRecord plugin,
    MediaItem tag, {
    int page = 1,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    return rt.getRecommendSheetsByTag(tag, page: page);
  }

  /// 歌单详情（歌曲列表）。
  Future<({List<Track> data, bool isEnd})> fetchSheetSongs(
    PluginRecord plugin,
    MediaItem sheet, {
    int page = 1,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    return rt.getMusicSheetInfo(sheet, page: page);
  }

  /// 歌手作品（单曲 / 专辑）。
  Future<({List<Object> data, bool isEnd})> fetchArtistWorks(
    PluginRecord plugin,
    MediaItem artist, {
    int page = 1,
    String type = 'music',
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    return rt.getArtistWorks(artist, page: page, type: type);
  }

  /// 专辑详情（歌曲列表）。
  Future<({List<Track> data, bool isEnd})> fetchAlbumSongs(
    PluginRecord plugin,
    MediaItem album, {
    int page = 1,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    return rt.getAlbumInfo(album, page: page);
  }

  Future<PluginRecord?> _ownerPlugin(Track item) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    final ownerId = item.pluginId;
    if (ownerId == null) return null;
    return repo.plugins.where((p) => p.id == ownerId).firstOrNull;
  }

  /// 把歌词草稿里的 URL 下载成文本，再组装成 [LyricDoc]。
  Future<LyricDoc?> _materializeLyric(LyricDoc doc) async {
    final main = await _resolveLrcText(doc.content);
    if (main.trim().isEmpty) return null;
    final trans = doc.translation;
    return LyricDoc(
      content: main,
      translation: trans == null ? null : await _resolveLrcText(trans),
    );
  }

  /// 歌词下载复用的 HttpClient（懒初始化，减少频繁建连开销）。
  HttpClient? _lrcClient;

  /// 把「可能是歌词 URL」的值解析成歌词文本。
  ///
  /// 只有 http(s) 才下载；普通文本原样返回，因此对绝大多数插件零额外开销。
  Future<String> _resolveLrcText(String value) async {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      return value;
    }
    try {
      final client = _lrcClient ??= (HttpClient()
        ..connectionTimeout = const Duration(seconds: 10));
      final request = await client.getUrl(uri);
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (response.statusCode != 200) return '';
      final bytes = await consolidateHttpClientResponseBytes(response)
          .timeout(const Duration(seconds: 15));
      return utf8.decode(bytes, allowMalformed: true).trim();
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.lyric,
        '下载歌词失败',
        fields: {'host': hostOf(value), 'kind': describeError(e)},
        exception: e,
      );
      return '';
    }
  }

  /// 只有 http(s) 源才走本地代理；其它协议（如本地文件）保持直连。
}

/// 插件内容服务的 provider。
///
/// 与播放无关的页面（歌单、专辑、歌手、推荐、评论）直接用它，
/// 不需要经由 `playerActionsProvider`。
final pluginContentServiceProvider = Provider<PluginContentService>((ref) {
  return PluginContentService(ref);
});

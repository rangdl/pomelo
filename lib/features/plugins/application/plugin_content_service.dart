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
import '../domain/lyric_request.dart';
import '../domain/plugin_record.dart';
import '../presentation/plugin_providers.dart';

/// 一次歌词请求的结果。
///
/// 必须区分「插件正常返回（可能是空）」与「最终失败」：只有前者才允许写
/// 「确认无歌词」的负缓存，否则一次网络抖动会让这首歌本会话再也取不到歌词。
sealed class LyricFetchOutcome {
  const LyricFetchOutcome();
}

/// 插件正常返回（[doc] 可能为 null 或空）。
class LyricFetchOk extends LyricFetchOutcome {
  const LyricFetchOk(this.doc);
  final LyricDoc? doc;
}

/// 插件抛错且重试后仍失败。
class LyricFetchFailed extends LyricFetchOutcome {
  const LyricFetchFailed();
}

/// 向插件索取内容：歌词、单曲详情、评论、分享链接导入、歌单/专辑/歌手。///
/// 从 `PlayerActions` 拆出。这些操作与「播放」无关——它们只负责把请求
/// 转给插件运行时并把结果归一成宿主模型，任何页面都可以单独用它们。
///
/// 依赖方向因此变成 plugins ← playback：播放层可以调用内容服务，
/// 而 plugins 的页面不再需要 import playback 的应用层。
class PluginContentService {
  PluginContentService(this._ref);

  final Ref _ref;

  /// 歌词正向缓存（有歌词时长期保留，歌词不会变）。
  final Map<String, LyricDoc> _lyricCache = {};

  /// 「确认无歌词」的短时负缓存。
  ///
  /// 与正向缓存分开：正向可以一直留着，负向必须过期——用户可能刚在别处
  /// 补了歌词，永久缓存会让本会话再也看不到。也避免「一次插件抖动」被
  /// 记成永久无歌词（写入条件见 [_loadLyric] 的 `hadError`）。
  final LyricNotFoundCache _lyricMissing = LyricNotFoundCache();

  /// 并发去重：同一首歌的多次并发请求共享一次执行。
  final LyricRequestDeduplicator _lyricRequests = LyricRequestDeduplicator();

  /// 失败重试策略（网络类退避重试，鉴权/不支持类不重试）。
  static const LyricRetryPolicy _lyricRetry = LyricRetryPolicy();

  /// 获取歌词（原文 + 翻译）。
  ///
  /// 顺序与 MusicFree 官方一致：**条目自带歌词** → 来源插件的 `getLyric` →
  /// 按音源 key 找其它声明了 `getLyric` 的插件兜底。拿不到返回 null。
  ///
  /// 三层保护（见 [LyricRequestDeduplicator] / [LyricNotFoundCache] /
  /// [LyricRetryPolicy]）：
  /// 1. 相同曲目并发请求只发一次（来回切歌很容易在几秒内重复请求同一首）；
  /// 2. 「确认无歌词」短时缓存，避免每次切回来都重新问一遍；
  /// 3. 网络类失败按指数退避重试，鉴权/不支持类不重试。
  Future<LyricDoc?> fetchLyric(Track item) {
    final cacheKey = _lyricKeyOf(item);
    final cached = _lyricCache[cacheKey];
    if (cached != null) return Future.value(cached);
    if (_lyricMissing.isMissing(cacheKey)) return Future.value(null);
    return _lyricRequests.run(cacheKey, () => _loadLyric(item, cacheKey));
  }

  /// 歌词缓存键：插件 id + 曲目 id（没有 id 时退回歌名）。
  static String _lyricKeyOf(Track item) =>
      '${item.pluginId ?? ''}:${item.id.isNotEmpty ? item.id : item.title}';

  Future<LyricDoc?> _loadLyric(Track item, String cacheKey) async {
    // 条目自带的歌词优先（歌词搜索类型在搜索阶段就带回了歌词）。
    final embedded = embeddedLyricOfTrack(item);
    if (embedded != null && !embedded.isEmpty) {
      final materialized = await _materializeLyric(embedded);
      return _rememberLyric(cacheKey, materialized);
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
      final outcome = await _getLyricWithRetry(
        plugin,
        item,
        sourceKey: sourceKey,
      );
      switch (outcome) {
        case LyricFetchOk(:final doc):
          if (doc == null || doc.isEmpty) continue; // 正常返回空：继续试下一个候选
          final materialized = await _materializeLyric(doc);
          if (materialized != null) {
            return _rememberLyric(cacheKey, materialized);
          }
        case LyricFetchFailed():
          hadError = true;
      }
    }

    // 失败不写负缓存：下次播放会再试一次。
    if (!hadError) _lyricMissing.markMissing(cacheKey);
    return null;
  }

  /// 记入正向缓存并清掉负缓存。
  LyricDoc? _rememberLyric(String cacheKey, LyricDoc? doc) {
    if (doc == null) return null;
    _lyricCache[cacheKey] = doc;
    _lyricMissing.markFound(cacheKey);
    return doc;
  }

  /// 调插件取歌词，网络类失败按 [LyricRetryPolicy] 退避重试。
  ///
  /// 必须区分「正常返回（可能是空）」与「最终失败」：前者才允许写负缓存。
  /// 用一个显式结果类型而不是 null 表示，否则会把失败误记成「确认无歌词」，
  /// 本会话内这首歌就再也取不到歌词了。
  Future<LyricFetchOutcome> _getLyricWithRetry(
    PluginRecord plugin,
    Track item, {
    String? sourceKey,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
        final doc = await rt.getLyric(
          item,
          sourceKey: sourceKey,
          timeout: const Duration(seconds: 30),
        );
        return LyricFetchOk(doc);
      } catch (e) {
        final delay = _lyricRetry.delayAfter(attempt);
        final retryable = LyricRetryPolicy.isRetryable(e);
        AppLogger.instance.warn(
          LogModule.lyric,
          retryable && delay != null ? '插件获取歌词失败，稍后重试' : '插件获取歌词失败',
          fields: {
            'plugin': plugin.id,
            'kind': describeError(e),
            'attempt': '${attempt + 1}',
            if (retryable && delay != null)
              'retryAfterMs': '${delay.inMilliseconds}',
          },
          exception: e,
        );
        if (!retryable || delay == null) return const LyricFetchFailed();
        await Future<void>.delayed(delay);
      }
    }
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
    final roma = doc.romanization;
    final words = doc.wordByWord;
    return LyricDoc(
      content: main,
      translation: trans == null ? null : await _resolveLrcText(trans),
      romanization: roma == null ? null : await _resolveLrcText(roma),
      wordByWord: words == null ? null : await _resolveLrcText(words),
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

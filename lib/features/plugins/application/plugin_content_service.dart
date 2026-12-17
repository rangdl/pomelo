import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show consolidateHttpClientResponseBytes;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/comment.dart';
import '../../../shared/models/lyric_candidate.dart';
import '../../../shared/models/lyric_doc.dart';
import '../../../shared/models/media_item.dart';
import '../../../shared/models/track.dart';
import '../compat/lyric_adapter.dart';
import '../domain/lyric_request.dart';
import '../data/plugin_repository.dart';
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

/// 一个歌词来源候选。
///
/// 来源有两类，性质不同：[embedded] 非空表示条目自带歌词（不经过插件），
/// 否则 [plugin] 是要调用的插件。来源选择 UI 按 [label] 展示，
/// 按 [id] 持久化用户的选择。
class LyricSourceOption {
  LyricSourceOption({
    required this.id,
    required this.label,
    this.plugin,
    this.sourceKey,
    this.embedded,
  });

  /// 条目内嵌歌词的固定 ID（不是插件，没有 pluginId 可用）。
  static const String embeddedId = '__embedded__';

  /// 稳定标识：插件来源用插件 id，内嵌用 [embeddedId]。
  final String id;

  /// 展示名，如插件名或「条目内嵌」。
  final String label;

  /// 要调用的插件；内嵌歌词为 null。
  final PluginRecord? plugin;

  /// 调用插件时传入的音源 key。
  final String? sourceKey;

  /// 条目自带的歌词草稿；非 null 时不走插件。
  final LyricDoc? embedded;

  /// 本次尝试是否抛过异常（用于决定能否写「确认无歌词」负缓存）。
  bool hadError = false;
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

  /// 歌词正向缓存（有歌词时长期保留，歌词不会变；按容量上限淘汰最旧的）。
  final LyricDocCache _lyricCache = LyricDocCache();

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
  ///
  /// [preferredSourceId] 是用户手动选择的来源 ID（见 [listLyricSources]）。
  /// 指定后只用这一个来源，不再兜底到其它来源——用户明确选了这一家，
  /// 静默换成别的会让人以为选择没生效。
  ///
  /// [pickedCandidate] 是用户在「选择歌词」弹窗里选中的**具体版本**
  /// （见 [searchLyricCandidates]）。它比来源更具体：来源决定「问哪个插件」，
  /// 候选决定「要哪个版本」。指定后直接按它取词，不做任何兜底。
  Future<LyricDoc?> fetchLyric(
    Track item, {
    String? preferredSourceId,
    LyricCandidate? pickedCandidate,
  }) {
    // 缓存键必须带上「选了哪一版」：否则切回自动匹配会命中手动那版的缓存。
    final cacheKey = _lyricKeyOf(item, preferredSourceId, pickedCandidate?.id);
    final cached = _lyricCache.get(cacheKey);
    if (cached != null) return Future.value(cached);
    if (_lyricMissing.isMissing(cacheKey)) return Future.value(null);
    return _lyricRequests.run(
      cacheKey,
      () => _loadLyric(
        item,
        cacheKey,
        preferredSourceId: preferredSourceId,
        pickedCandidate: pickedCandidate,
      ),
    );
  }

  /// 歌词缓存键：插件 id + 曲目 id（没有 id 时退回歌名）+ 指定来源 + 指定版本。
  static String _lyricKeyOf(
    Track item, [
    String? sourceId,
    String? candidateId,
  ]) =>
      '${item.pluginId ?? ''}:${item.id ?? item.title}'
      '${sourceId == null ? '' : '@$sourceId'}'
      '${candidateId == null ? '' : '#$candidateId'}';

  Future<LyricDoc?> _loadLyric(
    Track item,
    String cacheKey, {
    String? preferredSourceId,
    LyricCandidate? pickedCandidate,
  }) async {
    // 用户指定了具体版本：直接问产出它的那个插件，不兜底。
    // 指定了却取不到时返回 null，由界面提示「这个版本没取到歌词」——
    // 静默换一版会让人以为选择没生效。
    if (pickedCandidate != null) {
      return _tryPickedCandidate(pickedCandidate, item, cacheKey);
    }

    final repo = await _ref.read(pluginRepositoryProvider.future);
    final candidates = _lyricCandidates(item, repo);

    // 用户手动指定了来源：只试它，拿不到就返回 null。
    // 不做「失败了再往下兜底」——用户明确选了这一家，静默换成别的会让人
    // 以为选择没生效。界面负责提示「这个来源没歌词」。
    if (preferredSourceId != null) {
      final picked = candidates.where((c) => c.id == preferredSourceId);
      if (picked.isEmpty) return null;
      return _tryCandidate(picked.first, item, cacheKey);
    }

    // 未指定来源时按默认优先级逐个试，第一个有歌词的就用。
    //
    // 只有「所有候选都正常返回空」才算确认无歌词。若中途有插件抛异常
    // （超时、引擎被杀、网络抖动），不能写负缓存：否则这次失败会被记成
    // 「这首歌没有歌词」，本会话内再也不会重试。
    var hadError = false;
    for (final candidate in candidates) {
      final doc = await _tryCandidate(candidate, item, cacheKey);
      if (doc != null) return doc;
      if (candidate.hadError) hadError = true;
    }

    // 失败不写负缓存：下次播放会再试一次。
    if (!hadError) _lyricMissing.markMissing(cacheKey);
    return null;
  }

  /// 按用户选中的**具体歌词版本**取词。
  ///
  /// 与 [_tryCandidate] 的区别：这里没有「来源兜底」的概念，候选自带
  /// `pluginId`，只能问产出它的那个插件。取不到就返回 null。
  Future<LyricDoc?> _tryPickedCandidate(
    LyricCandidate candidate,
    Track item,
    String cacheKey,
  ) async {
    // 条目内嵌歌词：直接物化。
    if (candidate.embedded != null) {
      final materialized = await _materializeLyric(candidate.embedded!);
      return materialized == null
          ? null
          : _rememberLyric(cacheKey, materialized);
    }

    final repo = await _ref.read(pluginRepositoryProvider.future);
    final plugin = repo.plugins
        .where((p) => p.id == candidate.pluginId)
        .firstOrNull;
    if (plugin == null || !plugin.enabled) return null;

    final outcome = await _getLyricWithRetry(
      plugin,
      item,
      sourceKey: item.sourceKey,
      candidate: candidate,
    );
    switch (outcome) {
      case LyricFetchOk(:final doc):
        if (doc == null || doc.isEmpty) return null;
        final materialized = await _materializeLyric(doc);
        if (materialized == null) return null;
        return _rememberLyric(cacheKey, materialized);
      case LyricFetchFailed():
        return null;
    }
  }

  /// 按关键词搜索歌词版本（供「选择歌词」弹窗）。
  ///
  /// 问哪个插件：
  /// - 传了 [pluginId] 就用它（用户在弹窗里切换了插件）；
  /// - 否则优先曲目的来源插件，再退到任意一个声明了 `lyric` 搜索的插件。
  ///
  /// 返回空列表表示「搜不到」或「没有插件支持歌词搜索」，两者对用户都是
  /// 「没有找到匹配的歌词」，所以不再细分。
  Future<List<LyricCandidate>> searchLyricCandidates(
    Track item, {
    required String keyword,
    String? pluginId,
  }) async {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return const [];
    final repo = await _ref.read(pluginRepositoryProvider.future);

    final plugin = pluginId != null
        ? repo.plugins.where((p) => p.id == pluginId).firstOrNull
        : _lyricSearchPluginFor(item, repo);
    if (plugin == null || !plugin.enabled) return const [];
    // 只有声明了 `lyric` 搜索类型的插件才问——没声明的问也只会返回空。
    if (!plugin.supportedSearchTypes.contains('lyric')) return const [];

    try {
      final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
      final page = await rt.search(trimmed, type: 'lyric');
      return [
        for (final entry in page.data)
          if (entry is LyricCandidate) entry,
      ];
    } catch (e) {
      AppLogger.instance.warn(
        LogModule.lyric,
        '搜索歌词版本失败',
        fields: {'plugin': plugin.id, 'kind': describeError(e)},
        exception: e,
      );
      return const [];
    }
  }

  /// 列出可用于歌词搜索的插件（供弹窗的插件切换）。
  Future<List<PluginRecord>> listLyricSearchPlugins(Track item) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    return [
      for (final p in repo.enabledPlugins)
        if (p.supportedSearchTypes.contains('lyric') &&
            p.supportedMethods.contains('search'))
          p,
    ];
  }

  /// 默认用哪个插件搜歌词：曲目的来源插件优先，其次任意支持的。
  PluginRecord? _lyricSearchPluginFor(Track item, PluginRepository repo) {
    final ownerId = item.pluginId;
    if (ownerId != null) {
      final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
      if (owner != null &&
          owner.enabled &&
          owner.supportedSearchTypes.contains('lyric')) {
        return owner;
      }
    }
    return repo.enabledPlugins
        .where(
          (p) =>
              p.supportedSearchTypes.contains('lyric') &&
              p.supportedMethods.contains('search'),
        )
        .firstOrNull;
  }

  /// 试一个候选，成功则写缓存并返回。
  Future<LyricDoc?> _tryCandidate(
    LyricSourceOption candidate,
    Track item,
    String cacheKey,
  ) async {
    // 条目内嵌歌词不走插件，直接物化。
    if (candidate.embedded != null) {
      final materialized = await _materializeLyric(candidate.embedded!);
      return materialized == null
          ? null
          : _rememberLyric(cacheKey, materialized);
    }
    final plugin = candidate.plugin;
    if (plugin == null) return null;
    final outcome = await _getLyricWithRetry(
      plugin,
      item,
      sourceKey: candidate.sourceKey,
    );
    switch (outcome) {
      case LyricFetchOk(:final doc):
        if (doc == null || doc.isEmpty) return null; // 正常返回空：继续试下一个
        final materialized = await _materializeLyric(doc);
        if (materialized == null) return null;
        return _rememberLyric(cacheKey, materialized);
      case LyricFetchFailed():
        candidate.hadError = true;
        return null;
    }
  }

  /// 收集一首歌的歌词候选来源，按默认优先级排序。
  ///
  /// 顺序与改动前一致：条目内嵌歌词 → 来源插件的 `getLyric` → 按音源 key
  /// 找其它声明了 `getLyric` 的插件兜底。歌词来源选择 UI 直接展示这个列表。
  List<LyricSourceOption> _lyricCandidates(Track item, PluginRepository repo) {
    final out = <LyricSourceOption>[];

    // 条目自带的歌词优先（歌词搜索类型在搜索阶段就带回了歌词）。
    final embedded = embeddedLyricOfTrack(item);
    if (embedded != null && !embedded.isEmpty) {
      out.add(
        LyricSourceOption(
          id: LyricSourceOption.embeddedId,
          label: '条目内嵌',
          plugin: null,
          sourceKey: null,
          embedded: embedded,
        ),
      );
    }

    final ownerId = item.pluginId;
    final sourceKey = item.sourceKey;
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;
    if (owner != null &&
        owner.enabled &&
        owner.supportedMethods.contains('getLyric')) {
      out.add(
        LyricSourceOption(
          id: owner.id,
          label: owner.name,
          plugin: owner,
          sourceKey: sourceKey,
        ),
      );
    }
    if (sourceKey != null) {
      for (final p in repo.plugins) {
        if (p.id == ownerId || !p.enabled) continue;
        if (!p.supportedMethods.contains('getLyric')) continue;
        if (!p.sourceKeys.contains(sourceKey)) continue;
        out.add(
          LyricSourceOption(
            id: p.id,
            label: p.name,
            plugin: p,
            sourceKey: sourceKey,
          ),
        );
      }
    }
    return out;
  }

  /// 列出当前曲目可用的歌词来源（供来源选择 UI）。
  Future<List<LyricSourceOption>> listLyricSources(Track item) async {
    final repo = await _ref.read(pluginRepositoryProvider.future);
    return _lyricCandidates(item, repo);
  }

  /// 记入正向缓存并清掉负缓存。
  LyricDoc? _rememberLyric(String cacheKey, LyricDoc? doc) {
    if (doc == null) return null;
    _lyricCache.put(cacheKey, doc);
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
    LyricCandidate? candidate,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
        final doc = await rt.getLyric(
          item,
          sourceKey: sourceKey,
          candidate: candidate,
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

  /// 释放常驻资源（由 provider 销毁时调用）。
  void dispose() {
    _lrcClient?.close(force: true);
    _lrcClient = null;
    _lyricCache.clear();
  }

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
  final service = PluginContentService(ref);
  ref.onDispose(service.dispose);
  return service;
});

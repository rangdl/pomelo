import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/media_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/models/track_source.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../plugins/compat/source_adapter.dart';
import '../../plugins/data/plugin_repository.dart';
import '../../plugins/domain/fallback_chain.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/domain/source_keys.dart';
import '../../plugins/presentation/library_providers.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/runtime/plugin_worker.dart' show PluginCallException;
import '../data/media_link_cache.dart';
import '../domain/quality_downgrade.dart';
import '../domain/resolve_budget.dart';
import '../presentation/playback_providers.dart';
import '../domain/resolved_source.dart';

/// 取链与跨插件兜底。
///
/// 从 `PlayerActions` 拆出：这一段回答的是「这首歌的播放地址从哪来」——
/// 链接缓存、来源插件、条目直链、跨插件兜底、熔断与日志。播放怎么编排
/// （队列、自动切歌、失败重试）不在这里。
///
/// 拆开后可以脱离播放器单独测：给定仓库与插件桩，断言兜底顺序与熔断结果。
class SourceResolver {
  SourceResolver(Ref ref, {this.linkCache}) : _ref = ref;

  /// 取链只读不监听，但需要 provider 的类型信息，
  /// 因此保留 [Ref]：单测用 `ProviderContainer.read` 驱动即可。
  final Ref _ref;

  /// 可注入的链接缓存端口；为 null 时回退到全局实例（兼容现有单测）。
  final MediaLinkStore? linkCache;

  MediaLinkStore? get _links => linkCache ?? MediaLinkCache.instance;

  /// 解析播放地址。
  ///
  /// [quality] 为空时按用户当前音质偏好（[audioQualityProvider]）取链；
  /// 显式下载会传入指定档位，避免受全局偏好影响。
  ///
  /// [onStage] 在进入取链、切换兜底时回调，用于界面上的进度文案。
  Future<ResolvedSource> resolve(
    PluginRepository repo,
    Track item, {
    bool forceRefresh = false,
    AudioQuality? quality,
    void Function(PlaybackStage stage)? onStage,
    void Function(String pluginName, int index, int total)? onPlugin,
  }) async {
    // 文件源来源：`origin_kind = 'file'`，走宿主内置的 FileSource 读流，
    // 不经过插件运行时。本地归档（旧数据 `pluginId == 'local'`，绝对路径）
    // 仍先走下面的直读分支；文件源来源（相对路径 + fileSourceId）交给代理
    // 用 `FileSource.openRead` 转发 Range。
    final fileSources = item.trackSources
        .where((s) => s.isFileSource && s.pluginId != kLocalPluginId)
        .toList(growable: false);
    if (fileSources.isNotEmpty) {
      final resolved = await _resolveFileSource(item, fileSources);
      if (resolved != null) return resolved;
    }

    // 本地音乐库来源：`pluginId == 'local'`，`source.id` 是归档文件的绝对路径。
    // 不走插件、不查链接缓存，直接返回本地路径（随后由播放器交给本地代理）。
    // 文件已被用户删除/移动时跳过它，按其余来源重新取链。
    final local = item.sourceOfPlugin(kLocalPluginId);
    if (local != null && local.id.isNotEmpty) {
      final exists = await File(local.id).exists();
      if (exists) {
        AppLogger.instance.info(
          LogModule.resolve,
          '命中本地音乐库来源',
          fields: {...trackFields(item), 'path': local.id},
        );
        return ResolvedSource(local.id, null, null, null, local.identity);
      }
      AppLogger.instance.warn(
        LogModule.resolve,
        '本地音乐库文件不存在，回退其它来源',
        fields: {...trackFields(item), 'path': local.id},
      );
    }

    final ownerId = item.pluginId;
    final AudioQuality resolvedQuality =
        quality ?? _ref.read(audioQualityProvider);
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;

    // 整条兜底链的总预算：单插件单次调用可等 45s，串行 N 个插件最坏会
    // 让用户干等数分钟。每轮迭代前检查一次，耗尽就放弃剩余候选。
    final budget = ResolveBudget(total: resolveTotalBudget)..start();

    // 命中链接缓存直接复用，避免每次切歌都请求音源。缓存不设 TTL：
    // 地址失效由代理请求失败发现，再淘汰缓存重新取链。
    // 播放失败后的重试传 forceRefresh，跳过缓存重新向音源要地址。
    // 插件声明 cacheControl: "no-store" 时链接可复用性差，整条缓存链路都跳过。
    final cacheKey = mediaKey(item, resolvedQuality);
    final cacheable = owner?.disableLinkCache != true;
    final cached = (forceRefresh || !cacheable) ? null : _links?.get(cacheKey);
    if (cached != null) {
      AppLogger.instance.info(
        LogModule.resolve,
        '命中播放链接缓存',
        fields: {
          ...trackFields(item),
          'plugin': owner?.id ?? '未知',
          'quality': resolvedQuality.musicFreeValue,
        },
      );
      return ResolvedSource(cached.url, cached.headers);
    }

    onStage?.call(PlaybackStage.resolving);
    Object? primaryError;
    // 认证/设置类错误不参与跨插件兜底：换插件也不会替用户填 Token。
    var allowFallback = true;
    var attempts = 0;

    // 1) 按曲目已记录的来源逐个尝试。
    //
    // 这是「一歌多源」真正兑现的地方：同一首歌从酷狗和 QQ 各收藏过一次时，
    // 这里会先试首选来源，失败后试下一条，而不是拿主插件的 raw 去赌别的
    // 插件能解（旧兜底逻辑的问题）。
    final sources = item.trackSources;
    for (final candidateSource in sources) {
      // 文件源来源（含本地归档）在上面已经单独处理；这里跳过，避免去插件
      // 仓库里找一个不存在的插件。
      if (candidateSource.isFileSource) continue;
      final pluginId = candidateSource.pluginId;
      if (pluginId == null || pluginId.isEmpty) continue;
      if (pluginId == kLocalPluginId) continue;
      final sourcePlugin = repo.plugins
          .where((p) => p.id == pluginId)
          .firstOrNull;
      if (sourcePlugin == null) continue;
      if (!sourcePlugin.enabled) continue;
      if (sourcePlugin.disableResolve) continue;
      if (!sourcePlugin.canProvideMediaSource) continue;

      // 预算耗尽就停：继续试只会让用户多等几十秒。
      if (!budget.canContinue) {
        AppLogger.instance.warn(
          LogModule.resolve,
          '取链总预算耗尽，放弃剩余来源',
          fields: {
            ...trackFields(item),
            'budgetSeconds': '${budget.total.inSeconds}',
            'attempts': '$attempts',
            'remaining': '${sources.length - attempts}',
          },
        );
        primaryError ??= ResolveBudgetExhausted(
          budget.total,
          attempts: attempts,
        );
        break;
      }

      final breakerKey = BreakerKey(
        sourcePlugin.id,
        candidateSource.sourceKey ?? primarySourceKey(sourcePlugin) ?? '',
      );
      // 熔断中的来源直接跳过，不浪费一次网络请求。
      if (breakerKey.sourceKey.isNotEmpty &&
          _ref.read(circuitBreakerProvider).shouldSkip(breakerKey)) {
        AppLogger.instance.debug(
          LogModule.resolve,
          '来源处于熔断冷却期，跳过',
          fields: {
            'plugin': sourcePlugin.id,
            'identity': candidateSource.identity,
          },
        );
        continue;
      }
      onStage?.call(PlaybackStage.resolving);
      attempts++;
      try {
        final source = await resolveWith(
          sourcePlugin,
          item,
          resolvedQuality,
          sourceKey: candidateSource.sourceKey,
          trackSource: candidateSource,
        );
        _ref.read(circuitBreakerProvider).recordSuccess(breakerKey);
        AppLogger.instance.info(
          LogModule.resolve,
          '来源取链成功',
          fields: {
            ...trackFields(item),
            'plugin': sourcePlugin.id,
            'identity': candidateSource.identity,
            'quality': resolvedQuality.musicFreeValue,
            if (source.quality != null) 'actualQuality': source.quality!,
            'host': hostOf(source.url),
            // 完整地址：排查「上游给的文件本身有问题」时，需要把它拿到浏览器
            // 或 curl 里直接验。签名有时效，只在当次日志里有效。
            'url': source.url,
          },
        );
        remember(
          mediaKey(item, resolvedQuality, candidateSource),
          source,
          cacheable: cacheable,
        );
        return ResolvedSource(
          source.url,
          source.headers,
          source.userAgent,
          source.quality,
          candidateSource.identity,
        );
      } catch (e) {
        // 鉴权/设置/不支持等不可兜底错误优先于瞬时错误保留下来。
        if (skipFallback(e)) allowFallback = false;
        primaryError = prioritizeError(primaryError, e);
        if (breakerKey.sourceKey.isNotEmpty) {
          _ref.read(circuitBreakerProvider).recordFailure(breakerKey);
        }
        AppLogger.instance.warn(
          LogModule.resolve,
          '来源取链失败，尝试下一个来源',
          fields: {
            ...trackFields(item),
            'plugin': sourcePlugin.id,
            'identity': candidateSource.identity,
            'kind': describeError(e),
          },
          exception: e,
        );
        // 与 MusicFree 一致：插件取链失败时，条目自带的直链仍然可用。
        final direct = directSource(
          item,
          resolvedQuality,
          source: candidateSource,
        );
        if (direct != null) {
          AppLogger.instance.info(
            LogModule.resolve,
            '插件取链失败，回退条目自带直链',
            fields: {...trackFields(item), 'plugin': sourcePlugin.id},
          );
          remember(
            mediaKey(item, resolvedQuality, candidateSource),
            direct,
            cacheable: cacheable,
          );
          return ResolvedSource(
            direct.url,
            direct.headers,
            direct.userAgent,
            direct.quality,
            candidateSource.identity,
          );
        }
      }
    }

    // 没有任何可用来源（或全部失败）：退还条目自带直链。
    final fallbackDirect = directSource(item, resolvedQuality);
    if (fallbackDirect != null && sources.isEmpty) {
      AppLogger.instance.info(
        LogModule.resolve,
        '使用条目自带直链',
        fields: {...trackFields(item)},
      );
      remember(cacheKey, fallbackDirect, cacheable: cacheable);
      return fallbackDirect;
    }
    if (sources.isEmpty && owner != null && !owner.canProvideMediaSource) {
      primaryError = StateError('该插件不提供播放链接');
    }

    // 2) 跨插件兜底：同音源 key 的其它插件，按用户配置的兜底链排序。
    final sourceKeyForBreaker =
        item.sourceKey ?? (owner == null ? null : primarySourceKey(owner));
    final key = sourceKeyForBreaker;
    if (key != null && allowFallback) {
      final breaker = _ref.read(circuitBreakerProvider);
      final chains = _ref.read(fallbackChainsProvider);
      final candidates = repo
          .fallbackCandidates(
            key,
            excludeId: ownerId,
            orderedIds: chains.chainFor(key),
          )
          // 熔断中的插件直接跳过，不浪费一次网络请求。
          .where((p) => !breaker.shouldSkip(BreakerKey(p.id, key)))
          .toList(growable: false);
      if (candidates.isNotEmpty) {
        // 主插件已失败（或被禁用），接下来换插件兜底：同步进度文案。
        onStage?.call(const FallbackStage(pluginName: ''));
        for (final (i, candidate) in candidates.indexed) {
          // 跨插件兜底同样受总预算约束。
          if (!budget.canContinue) {
            AppLogger.instance.warn(
              LogModule.resolve,
              '取链总预算耗尽，放弃剩余兜底插件',
              fields: {
                ...trackFields(item),
                'budgetSeconds': '${budget.total.inSeconds}',
                'attempts': '$attempts',
                'remaining': '${candidates.length - i}',
              },
            );
            primaryError ??= ResolveBudgetExhausted(
              budget.total,
              attempts: attempts,
            );
            break;
          }
          onPlugin?.call(candidate.displayName, i + 1, candidates.length);
          attempts++;
          try {
            final source = await resolveWith(
              candidate,
              item,
              resolvedQuality,
              sourceKey: key,
            );
            breaker.recordSuccess(BreakerKey(candidate.id, key));
            AppLogger.instance.info(
              LogModule.resolve,
              '兜底取链成功',
              fields: {
                ...trackFields(item),
                'plugin': candidate.id,
                'sourceKey': key,
                if (source.quality != null) 'actualQuality': source.quality!,
                'host': hostOf(source.url),
                // 完整地址：排查「上游给的文件本身有问题」时，需要把它拿到
                // 浏览器或 curl 里直接验。签名有时效，只在当次日志里有效。
                'url': source.url,
              },
            );
            remember(cacheKey, source, cacheable: cacheable);
            unawaited(
              _rememberFallbackSource(
                item,
                pluginId: candidate.id,
                sourceKey: key,
                sourceId: item.primarySource?.id ?? '',
              ),
            );
            return source;
          } catch (e) {
            breaker.recordFailure(BreakerKey(candidate.id, key));
            primaryError = prioritizeError(primaryError, e);
            AppLogger.instance.warn(
              LogModule.resolve,
              '兜底插件取链失败',
              fields: {
                ...trackFields(item),
                'plugin': candidate.id,
                'try': '${i + 1}/${candidates.length}',
                'kind': describeError(e),
              },
              exception: e,
            );
          }
        }
      }
    }

    AppLogger.instance.error(
      LogModule.resolve,
      '全部取链方式失败',
      fields: {
        ...trackFields(item),
        'plugin': owner?.id ?? '未知',
        'sourceKey': sourceKeyForBreaker ?? '无',
        'kind': describeError(primaryError),
        'elapsedMs': '${budget.elapsed.inMilliseconds}',
        'attempts': '$attempts',
      },
      exception: primaryError,
    );
    final ownerDisabled = owner != null && owner.disableResolve;
    // 预算耗尽时给一句能解释「为什么没试完」的提示。
    if (primaryError is ResolveBudgetExhausted) {
      throw StateError('取链等待超过 ${budget.total.inSeconds} 秒，已放弃剩余来源');
    }
    if (ownerDisabled) {
      throw StateError('来源插件已禁用取链，且没有可用的兜底插件');
    }
    // 保留上游的 typed 错误（如 AUTH_REQUIRED / 网络异常），让调用方能按
    // 类型分类、提示与决定是否重试；只有兜底性的 StateError 才用统一文案。
    if (primaryError != null && primaryError is! StateError) {
      throw primaryError;
    }
    throw StateError('无法获取有效的播放链接');
  }

  /// 解析文件源来源：找到对应 `file_sources` 行并确认文件可达。
  ///
  /// 返回带文件源信息的 [ResolvedSource]（`url` 为空串，由代理用
  /// `FileSource.openRead` 转发）；全部不可达返回 null，让调用方继续尝试
  /// 其它插件来源。
  Future<ResolvedSource?> _resolveFileSource(
    Track item,
    List<TrackSource> sources,
  ) async {
    final repo = _ref.read(fileSourceRepositoryProvider);
    for (final source in sources) {
      final fileSourceId = source.fileSourceId;
      final path = source.filePath ?? source.id;
      if (fileSourceId == null || path.isEmpty) continue;
      try {
        final row = await repo.getById(fileSourceId);
        if (row == null || !row.enabled) continue;
        final fileSource = await repo.openSource(row);
        final stat = await fileSource.stat(path);
        if (stat == null || stat.isDirectory) continue;
        AppLogger.instance.info(
          LogModule.resolve,
          '命中文件源来源',
          fields: {
            ...trackFields(item),
            'fileSourceId': '$fileSourceId',
            'path': path,
            'kind': row.kind,
          },
        );
        return ResolvedSource(
          '',
          null,
          null,
          null,
          source.identity,
          null,
          fileSourceId,
          path,
          source.startMs,
          source.endMs,
        );
      } catch (e) {
        AppLogger.instance.warn(
          LogModule.resolve,
          '文件源来源不可用，尝试下一个来源',
          fields: {
            ...trackFields(item),
            'fileSourceId': '$fileSourceId',
            'path': path,
            'kind': describeError(e),
          },
          exception: e,
        );
      }
    }
    return null;
  }

  /// 整条兜底链的总预算。
  ///
  /// 取 60s：单插件单次最长 45s，留出「主插件超时后还能再试一个兜底」
  /// 的余量；再长用户就会以为卡死。
  static const Duration resolveTotalBudget = Duration(seconds: 60);

  /// 日志用的曲目字段：音源、歌名、歌手、曲目 id。
  ///
  /// 字段顺序固定为 source → track → artist → id，便于扫读和检索。
  Map<String, String> trackFields(Track? item) {
    if (item == null) return const {};
    final title = item.title.trim();
    final artist = item.artist;
    final id = item.id?.toString() ?? '';
    final source = (item.sourceKey ?? '').trim();
    return {
      if (source.isNotEmpty) 'source': source,
      'track': title.isEmpty ? '未知曲目' : title,
      if (artist.isNotEmpty) 'artist': artist,
      if (id.isNotEmpty) 'id': id,
    };
  }

  /// 一首歌的稳定缓存键：**来源 identity** + 音质。
  ///
  /// 必须带来源：同一首歌的不同音源音质、文件、失效时间都不同，共用缓存
  /// 会放错版本（见 `docs/local-library-plan.md` §6.3）。
  ///
  /// [source] 为空时退回首选来源；Track 完全没有来源时（极少见）退回
  /// 「插件 id + 曲目 id」，保持与旧行为一致。
  ///
  /// [actualQuality] 是插件实际返回的档位（可能因降级低于请求档位）：
  /// 传入时会替代 [quality] 进键，避免「请求无损但只拿到 320k」时把低档
  /// 内容缓存到无损键下。多数 MusicFree / LX 插件不回填该字段，此时为 null，
  /// 仍按请求档位建键。
  String mediaKey(
    Track item, [
    AudioQuality? quality,
    TrackSource? source,
    String? actualQuality,
  ]) {
    final AudioQuality q = quality ?? _ref.read(audioQualityProvider);
    final s = source ?? item.primarySource;
    final identity = s?.identity ?? '';
    final owner = s?.pluginId ?? item.pluginId ?? '';
    final id = s?.id ?? item.id?.toString() ?? '';
    // 有来源 identity 就用它（shared 源会跨插件复用，私人源带插件前缀）；
    // 没有时退回「插件 id + 曲目 id / 歌名」，保证不同曲目不会撞键。
    final key = identity.isNotEmpty
        ? identity
        : '$owner:${id.isNotEmpty ? id : item.title}';
    final actualKey = qualityKeyOf(actualQuality);
    final qualityToken = switch (actualKey) {
      kQuality128k => AudioQuality.low.musicFreeValue,
      kQuality320k => AudioQuality.standard.musicFreeValue,
      kQualityFlac => AudioQuality.high.musicFreeValue,
      kQualityFlac24bit => AudioQuality.lossless.musicFreeValue,
      _ => q.musicFreeValue,
    };
    // 只用本地媒体库 id（或来源 identity）+ 来源 + 音质作键，
    // 不再拼歌手名等展示字段，避免改名就换键。
    final trackToken = item.id != null ? '#${item.id}' : key;
    return '$trackToken:$key:$qualityToken';
  }

  /// 按 identity 在曲目的来源里找对应的一条；找不到返回 null。
  TrackSource? sourceByIdentity(Track item, String? identity) {
    if (identity == null || identity.isEmpty) return null;
    for (final s in item.trackSources) {
      if (s.identity == identity) return s;
    }
    return null;
  }

  /// 兜底成功的新来源回写为 `track_sources`（仅当曲目已入库）。
  ///
  /// 这样下次播放按来源列表就能命中，不必每次重走兜底链。
  Future<void> _rememberFallbackSource(
    Track item, {
    required String pluginId,
    required String sourceKey,
    required String sourceId,
  }) async {
    final trackId = item.id;
    if (trackId == null || sourceId.isEmpty) return;
    if (item.sourceOfPlugin(pluginId) != null) return;
    try {
      final repo = await _ref.read(trackLibraryRepositoryProvider.future);
      await repo.appendFallbackSource(
        trackId,
        pluginId: pluginId,
        sourceKey: sourceKey,
        sourceId: sourceId,
      );
    } catch (e) {
      AppLogger.instance.debug(
        LogModule.resolve,
        '回写兜底来源失败（不影响播放）',
        fields: {'kind': describeError(e)},
      );
    }
  }

  /// 把解析结果写入链接缓存（失败静默）。
  ///
  /// [cacheable] 为 false（插件声明 `no-store`）时不写，避免复用很快就会失效的地址。
  void remember(
    String cacheKey,
    ResolvedSource source, {
    bool cacheable = true,
  }) {
    if (!cacheable) return;
    _links?.put(
      cacheKey,
      source.url,
      source.headers,
      expiresAt: source.expiresAt,
    );
  }

  /// 从条目自带的直链取播放地址（MusicFree 的兜底顺序）。
  ///
  /// [source] 指定具体来源时读该来源的 raw；缺省读首选来源。
  ResolvedSource? directSource(
    Track item,
    AudioQuality quality, {
    TrackSource? source,
  }) {
    final media = directSourceOf(item, quality, source: source);
    return media == null
        ? null
        : ResolvedSource(media.url, media.headers, null, media.quality);
  }

  /// 这些错误码换插件也无解，跳过跨插件兜底。
  static bool skipFallback(Object error) {
    if (error is UnsupportedError) return true;
    if (error is! PluginCallException) return false;
    return error.code == 'AUTH_REQUIRED' ||
        error.code == 'INVALID_SETTINGS' ||
        error.code == 'UNSUPPORTED';
  }

  /// 合并两次失败：不可兜底的错误优先，同为可兜底时保留最近一次。
  static Object prioritizeError(Object? current, Object next) {
    if (current == null) return next;
    if (skipFallback(current)) return current;
    if (skipFallback(next)) return next;
    return next;
  }

  /// 用指定插件取链，**按档位逐级降级**。
  ///
  /// 为什么需要降级：上游在请求音质不可用时常**静默返回更低音质**
  /// （拿 320k 的地址冒充 flac），有时直接报错。「拿到链接」不等于
  /// 「拿到请求的音质」。所以：
  ///
  /// 1. 按 [qualityFallbackOrder] 逐档请求；
  /// 2. 插件**回填了** `quality` 时核对：一致就接受，更低就继续降档
  ///    （用户明确想要无损，不能默默给 128k 就算成功）；
  /// 3. 插件**没回填** `quality`（多数 MusicFree / LX 插件）时无法校验，
  ///    接受——否则会平白多请求三次。
  ///
  /// 只在档位确实比请求低时才继续降；降到最低仍拿不到更高档，就返回
  /// 最后拿到的那条（有总比没有好，日志里能看出实际档位）。
  Future<ResolvedSource> resolveWith(
    PluginRecord plugin,
    Track track,
    AudioQuality quality, {
    String? sourceKey,
    TrackSource? trackSource,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    final plan = QualityDowngradePlan(quality.pmValue);

    ResolvedSource? lastAcceptable;
    Object? lastError;

    for (var i = 0; i < plan.tiers.length; i++) {
      final tier = plan.tiers[i];
      final MediaSource? source;
      try {
        source = await getMediaSourceWithRetry(
          () => rt.getMediaSource(
            track,
            // 降级时把统一档位名换回该插件格式的写法。
            plan.valueFor(tier, isPm: plugin.isPm),
            sourceKey: sourceKey,
            trackSource: trackSource,
          ),
        );
      } catch (e) {
        // 鉴权/设置/不支持等错误换档位也无解：有已接受的兜底档位就直接用它，
        // 否则立即把原始错误向上抛，不再降级。
        if (skipFallback(e)) {
          AppLogger.instance.debug(
            LogModule.resolve,
            '该档位取链失败且错误不可兜底，停止降级',
            fields: {
              'plugin': plugin.id,
              'tier': tier,
              'kind': describeError(e),
            },
          );
          if (lastAcceptable != null) break;
          rethrow;
        }
        // 某一档报错（常见：该档位不可用）→ 继续降档；全部失败才抛。
        lastError = e;
        final next = plan.next(i);
        if (next != null) {
          AppLogger.instance.debug(
            LogModule.resolve,
            '该档位取链失败，降档重试',
            fields: {
              'plugin': plugin.id,
              'tier': tier,
              'next': next,
              'kind': describeError(e),
            },
          );
        }
        continue;
      }
      if (source == null || source.url.trim().isEmpty) {
        // 插件正常返回空：只在还没有更有意义的错误时补一个通用错误，
        // 不能覆盖前面档位抛出的 typed 错误（否则鉴权失败会被误判为
        // 「调度失败」，进而错误地参与跨插件兜底）。
        lastError ??= StateError('插件未返回可播放地址');
        continue;
      }

      final resolved = ResolvedSource(
        source.url.trim(),
        source.headers.isEmpty ? null : source.headers,
        headerValue(source.headers, 'user-agent'),
        source.quality,
        null,
        source.expiresAt,
      );
      if (plan.verdict(source.quality, i) == QualityVerdict.accept) {
        return resolved;
      }
      // 上游静默给了更低档：记下来作为兜底，继续往下降。
      lastAcceptable = resolved;
      AppLogger.instance.debug(
        LogModule.resolve,
        '上游返回的音质低于请求，继续降档',
        fields: {
          'plugin': plugin.id,
          'requested': tier,
          'actual': qualityKeyOf(source.quality) ?? '未知',
        },
      );
    }

    if (lastAcceptable != null) return lastAcceptable;
    if (lastError != null) throw lastError;
    throw StateError('插件未返回可播放地址');
  }

  /// 取链失败后重试一次（官方 `getMediaSource` 的 `retryCount = 1`）。
  ///
  /// 只重试可重试的异常；返回空由调用方的降级循环处理。鉴权/设置/不支持
  /// 等不可兜底错误重试无意义，直接原样抛出；宿主调用超时会终止整个运行时，
  /// 那种情况下 [retry] 会直接抛出，不会重复等待一个已死掉的引擎。
  Future<MediaSource?> getMediaSourceWithRetry(
    Future<MediaSource?> Function() retry,
  ) async {
    try {
      return await retry();
    } catch (e) {
      if (skipFallback(e)) rethrow;
      AppLogger.instance.debug(
        LogModule.resolve,
        '取链失败，150ms 后重试一次',
        fields: {'kind': describeError(e)},
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
    return retry();
  }

  /// 大小写不敏感地取请求头值。
  String? headerValue(Map<String, String> headers, String name) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) {
        return entry.value.trim().isEmpty ? null : entry.value.trim();
      }
    }
    return null;
  }
}

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/media_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/audio_quality.dart';
import '../../../shared/settings/theme_mode.dart';
import '../../plugins/compat/source_adapter.dart';
import '../../plugins/data/plugin_repository.dart';
import '../../plugins/domain/fallback_chain.dart';
import '../../plugins/domain/plugin_record.dart';
import '../../plugins/domain/source_keys.dart';
import '../../plugins/presentation/plugin_providers.dart';
import '../../plugins/runtime/plugin_worker.dart' show PluginCallException;
import '../data/media_link_cache.dart';
import '../presentation/playback_providers.dart';
import 'player_actions.dart' show ResolvedSource;

/// 取链与跨插件兜底。
///
/// 从 `PlayerActions` 拆出：这一段回答的是「这首歌的播放地址从哪来」——
/// 链接缓存、来源插件、条目直链、跨插件兜底、熔断与日志。播放怎么编排
/// （队列、自动切歌、失败重试）不在这里。
///
/// 拆开后可以脱离播放器单独测：给定仓库与插件桩，断言兜底顺序与熔断结果。
class SourceResolver {
  SourceResolver(Ref ref) : _ref = ref;

  /// 取链只读不监听，但需要 provider 的类型信息，
  /// 因此保留 [Ref]：单测用 `ProviderContainer.read` 驱动即可。
  final Ref _ref;

  /// 解析播放地址。
  ///
  /// [onStage] 在进入取链、切换兜底时回调，用于界面上的进度文案。
  Future<ResolvedSource> resolve(
    PluginRepository repo,
    Track item, {
    bool forceRefresh = false,
    void Function(PlaybackStage stage)? onStage,
    void Function(String pluginName, int index, int total)? onPlugin,
  }) async {
    final ownerId = item.pluginId;
    final quality = _ref.read(audioQualityProvider);
    final owner = repo.plugins.where((p) => p.id == ownerId).firstOrNull;

    // 命中链接缓存（10 分钟内）直接复用，避免每次切歌都请求音源。
    // 播放失败后的重试传 forceRefresh，跳过缓存重新向音源要地址。
    // 插件声明 cacheControl: "no-store" 时链接可复用性差，整条缓存链路都跳过。
    final cacheKey = mediaKey(item, quality);
    final cacheable = owner?.disableLinkCache != true;
    final cached = (forceRefresh || !cacheable)
        ? null
        : MediaLinkCache.instance?.get(cacheKey);
    if (cached != null) {
      AppLogger.instance.info(
        LogModule.resolve,
        '命中播放链接缓存',
        fields: {
          ...trackFields(item),
          'plugin': owner?.id ?? '未知',
          'quality': quality.musicFreeValue,
        },
      );
      return ResolvedSource(cached.url, cached.headers);
    }

    onStage?.call(PlaybackStage.resolving);
    Object? primaryError;
    // 认证/设置类错误不参与跨插件兜底：换插件也不会替用户填 Token。
    var allowFallback = true;
    // 音源 key 提前算好：主插件失败时也要按 (插件, key) 记熔断。
    final sourceKeyForBreaker =
        item.sourceKey ?? (owner == null ? null : primarySourceKey(owner));

    // 1) 来源插件自带取链（用户可对该插件勾选「禁用取链」直接走兜底）。
    if (owner != null && owner.enabled && owner.canProvideMediaSource) {
      if (owner.disableResolve) {
        AppLogger.instance.info(
          LogModule.resolve,
          '来源插件已禁用取链，直接走兜底',
          fields: {...trackFields(item), 'plugin': owner.id},
        );
      } else {
        onStage?.call(PlaybackStage.resolving);
        try {
          final source = await resolveWith(owner, item, quality);
          if (sourceKeyForBreaker != null) {
            _ref
                .read(circuitBreakerProvider)
                .recordSuccess(BreakerKey(owner.id, sourceKeyForBreaker));
          }
          AppLogger.instance.info(
            LogModule.resolve,
            '来源插件取链成功',
            fields: {
              ...trackFields(item),
              'plugin': owner.id,
              'quality': quality.musicFreeValue,
              'host': hostOf(source.url),
            },
          );
          remember(cacheKey, source, cacheable: cacheable);
          return source;
        } catch (e) {
          primaryError = e;
          if (skipFallback(e)) allowFallback = false;
          if (sourceKeyForBreaker != null) {
            _ref
                .read(circuitBreakerProvider)
                .recordFailure(BreakerKey(owner.id, sourceKeyForBreaker));
          }
          AppLogger.instance.warn(
            LogModule.resolve,
            '来源插件取链失败，转入兜底',
            fields: {
              ...trackFields(item),
              'plugin': owner.id,
              'kind': describeError(e),
            },
            exception: e,
          );
          // 与 MusicFree 一致：插件取链失败时，条目自带的直链仍然可用。
          final direct = directSource(item, quality);
          if (direct != null) {
            AppLogger.instance.info(
              LogModule.resolve,
              '插件取链失败，回退条目自带直链',
              fields: {...trackFields(item), 'plugin': owner.id},
            );
            remember(cacheKey, direct, cacheable: cacheable);
            return direct;
          }
        }
      }
    } else {
      // 插件没有实现 getMediaSource（如纯榜单/直链型插件）：与 MusicFree 一致，
      // 直接使用曲目自带的 url / qualities[quality].url。
      final direct = directSource(item, quality);
      if (direct != null) {
        AppLogger.instance.info(
          LogModule.resolve,
          '使用条目自带直链',
          fields: {...trackFields(item)},
        );
        remember(cacheKey, direct, cacheable: cacheable);
        return direct;
      }
      if (owner != null && !owner.canProvideMediaSource) {
        primaryError = StateError('该插件不提供播放链接');
      }
    }

    // 2) 跨插件兜底：同音源 key 的其它插件，按用户配置的兜底链排序。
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
          onPlugin?.call(candidate.displayName, i + 1, candidates.length);
          try {
            final source = await resolveWith(
              candidate,
              item,
              quality,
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
                'host': hostOf(source.url),
              },
            );
            remember(cacheKey, source, cacheable: cacheable);
            return source;
          } catch (e) {
            breaker.recordFailure(BreakerKey(candidate.id, key));
            primaryError ??= e;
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
      },
      exception: primaryError,
    );
    final ownerDisabled = owner != null && owner.disableResolve;
    throw StateError(ownerDisabled ? '来源插件已禁用取链，且没有可用的兜底插件' : '无法获取有效的播放链接');
  }

  /// 日志用的曲目字段：音源、歌名、歌手、曲目 id。
  ///
  /// 字段顺序固定为 source → track → artist → id，便于扫读和检索。
  Map<String, String> trackFields(Track? item) {
    if (item == null) return const {};
    final title = item.title.trim();
    final artist = item.artist;
    final id = item.id.trim();
    final source = (item.sourceKey ?? '').trim();
    return {
      if (source.isNotEmpty) 'source': source,
      'track': title.isEmpty ? '未知曲目' : title,
      if (artist.isNotEmpty) 'artist': artist,
      if (id.isNotEmpty) 'id': id,
    };
  }

  /// 一首歌的稳定缓存键：来源插件 + 曲目 id + 音质。
  ///
  /// 播放地址会变（带签名），但同一首歌应复用同一份链接缓存与音频缓存。
  String mediaKey(Track item, [AudioQuality? quality]) {
    final AudioQuality q = quality ?? _ref.read(audioQualityProvider);
    final owner = item.pluginId ?? '';
    final id = item.id.isNotEmpty ? item.id : item.title;
    return '$owner:$id:${item.artist}:${q.musicFreeValue}';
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
    MediaLinkCache.instance?.put(cacheKey, source.url, source.headers);
  }

  /// 从条目自带的直链取播放地址（MusicFree 的兜底顺序）。
  ResolvedSource? directSource(Track item, AudioQuality quality) {
    final source = directSourceOf(item, quality);
    return source == null
        ? null
        : ResolvedSource(source.url, source.headers, null, source.quality);
  }

  /// 这些错误码换插件也无解，跳过跨插件兜底。
  static bool skipFallback(Object error) {
    if (error is! PluginCallException) return false;
    return error.code == 'AUTH_REQUIRED' ||
        error.code == 'INVALID_SETTINGS' ||
        error.code == 'UNSUPPORTED';
  }

  Future<ResolvedSource> resolveWith(
    PluginRecord plugin,
    Track track,
    AudioQuality quality, {
    String? sourceKey,
  }) async {
    final rt = await _ref.read(pluginRuntimeProvider(plugin.id).future);
    // 与官方一致：失败后隔 150ms 再试一次。不少平台的取链接口有瞬时抖动，
    // 单次失败就切兜底会白白换掉一个本来可用的插件。
    final source = await getMediaSourceWithRetry(
      () => rt.getMediaSource(
        track,
        // PM 插件用规范档位名，MusicFree/LX 走各自的历史取值。
        plugin.isPm ? quality.pmValue : quality.musicFreeValue,
        sourceKey: sourceKey,
      ),
    );
    if (source == null || source.url.trim().isEmpty) {
      throw StateError('插件未返回可播放地址');
    }
    return ResolvedSource(
      source.url.trim(),
      source.headers.isEmpty ? null : source.headers,
      headerValue(source.headers, 'user-agent'),
      source.quality,
    );
  }

  /// 取链失败后重试一次（官方 `getMediaSource` 的 `retryCount = 1`）。
  ///
  /// 只重试"插件返回空/抛错"的情况；宿主调用超时会终止整个运行时，
  /// 那种情况下 [retry] 会直接抛出，不会重复等待一个已死掉的引擎。
  Future<MediaSource?> getMediaSourceWithRetry(
    Future<MediaSource?> Function() retry,
  ) async {
    try {
      return await retry();
    } catch (e) {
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

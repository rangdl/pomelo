/// 「边听边存」归档服务：完整缓存落盘（或被命中）后写标签、移入本地音乐库并入库。
///
/// 流程（只在设置开关打开时执行）：
/// 1. 按 cacheKey 找到对应曲目（代理登记时的曲目，由上层传入）；
/// 2. 等该缓存文件的活跃读取结束，避免写标签/移动文件打断正在播放的流；
/// 3. 嗅探缓存文件的真实音频类型，决定归档扩展名；
/// 4. 写音频标签（title/artist/album/封面等），失败只记日志继续；
/// 5. 移入本地音乐库目录（用户可见），重名自动追加序号；
/// 6. 把代理里原曲目地址（`/media?type=track|library`）改指向归档文件
///    （正在播放的后续 seek 仍能命中），再延迟删除缓存副本；
/// 7. 确保曲目已入媒体库，并追加一条本地来源（`pluginId == kLocalPluginId`，
///    `id` 存归档文件绝对路径）。
///
/// 任一步失败都保留缓存文件，避免「既没入库又没缓存」。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../../shared/logging/app_logger.dart';
import '../../../shared/models/local_source.dart';
import '../../../shared/models/track.dart';
import '../../../shared/settings/offline_library.dart';
import '../../playback/data/media_proxy_http_utils.dart';
import '../../playback/data/media_proxy_server.dart';
import 'audio_tag_writer.dart';
import 'audiotags_tag_writer.dart';
import '../domain/library_task_result.dart';
import 'track_library_repository.dart';

/// 归档结果（供日志与测试断言）。
class ArchiveOutcome {
  const ArchiveOutcome._({required this.archivedPath, this.trackId});

  final String archivedPath;
  final int? trackId;
}

/// 「边听边存」归档服务。
class LocalArchiveService {
  LocalArchiveService({
    required TrackLibraryRepository repo,
    required MediaProxyServer proxy,
    required bool Function() isEnabled,
    AudioTagWriter tagWriter = const AudiotagsTagWriter(),
    Future<Directory> Function()? resolveDirectory,
  }) : this._(
         repo,
         proxy,
         isEnabled,
         tagWriter,
         resolveDirectory ?? _defaultDirectory,
       );

  LocalArchiveService._(
    this._repo,
    this._proxy,
    this._isEnabled,
    this._tagWriter,
    this._resolveDirectory,
  );

  final TrackLibraryRepository _repo;
  final MediaProxyServer _proxy;
  final bool Function() _isEnabled;
  final AudioTagWriter _tagWriter;
  final Future<Directory> Function() _resolveDirectory;

  /// 当前进程的归档服务实例。
  ///
  /// 归档发生在播放代理的后台回调里（不经过 Riverpod），装配层（`main`）
  /// 把它挂在这里，界面侧的监听器（`app/` 装配层）订阅 [events] 把结果
  /// 汇入任务结果页。未装配时为 null（单测 / 未启用时）。
  static LocalArchiveService? instance;

  /// 归档结果事件流（每次归档成功/失败推一条）。
  Stream<ArchiveTaskEvent> get events => _events.stream;
  final StreamController<ArchiveTaskEvent> _events =
      StreamController<ArchiveTaskEvent>.broadcast();

  void dispose() {
    if (!_events.isClosed) _events.close();
  }

  void _emit(ArchiveTaskEvent event) {
    if (_events.isClosed) return;
    _events.add(event);
  }

  /// 同一 cacheKey 的同一种归档串行执行，避免同一首歌被并发归档两次。
  ///
  /// key 包含 cacheKey + 参数：显式下载（`force: true` / `emitEvent: false`）
  /// 与「边听边存」不是同一件事，复用对方的在途 future 会让 `emitEvent: false`
  /// 失效，失败时也只会释放先发起方的认领标记与缓存。
  final Map<String, Future<ArchiveOutcome?>> _inFlight = {};

  static String _inFlightKey({
    required String cacheKey,
    required String cacheId,
    required bool force,
    required bool emitEvent,
  }) =>
      '$cacheKey|$cacheId|${force ? 'force' : 'auto'}|'
      '${emitEvent ? 'event' : 'silent'}';

  static Future<Directory> _defaultDirectory() async {
    return resolveLocalLibraryDirectory();
  }

  /// 代理认领回调（[MediaProxyServer.onAudioCached]）。
  ///
  /// 必须同步返回「是否认领」：开关关闭、找不到曲目时返回 false，代理保持
  /// 原行为；认领后异步执行归档，失败保留缓存。
  bool claim(
    String cacheKey,
    String cacheId,
    File audioFile,
    String? contentType,
  ) {
    if (!_isEnabled()) return false;
    final track = _proxy.trackForCacheKey(cacheKey);
    if (track == null || track.primarySource == null) return false;
    unawaited(
      archive(
        cacheKey: cacheKey,
        cacheId: cacheId,
        audioFile: audioFile,
        contentType: contentType,
        track: track,
      ),
    );
    return true;
  }

  /// 归档一首刚完成缓存（或已缓存）的曲目。
  ///
  /// [force] 为 true 时忽略「边听边存」开关——显式下载必须归档；
  /// [emitEvent] 为 false 时不向归档结果流推送（显式下载有独立的任务状态）。
  ///
  /// 返回 null 表示本次未归档（文件不存在 / 归档失败）。
  Future<ArchiveOutcome?> archive({
    required String cacheKey,
    required String cacheId,
    required File audioFile,
    String? contentType,
    required Track track,
    bool force = false,
    bool emitEvent = true,
  }) {
    final key = _inFlightKey(
      cacheKey: cacheKey,
      cacheId: cacheId,
      force: force,
      emitEvent: emitEvent,
    );
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future =
        _archiveInternal(
          cacheKey: cacheKey,
          cacheId: cacheId,
          audioFile: audioFile,
          contentType: contentType,
          track: track,
          force: force,
          emitEvent: emitEvent,
        ).whenComplete(() {
          // 用块体丢弃 `Map.remove` 的返回值：直接 `=> _inFlight.remove(...)`
          // 会把同一个 Future 返回给 whenComplete，导致它等自己、永远不完成。
          _inFlight.remove(key);
        });
    _inFlight[key] = future;
    return future;
  }

  Future<ArchiveOutcome?> _archiveInternal({
    required String cacheKey,
    required String cacheId,
    required File audioFile,
    String? contentType,
    required Track track,
    bool force = false,
    bool emitEvent = true,
  }) async {
    try {
      if (!await audioFile.exists()) return null;
      if (!force && !_isEnabled()) return null;

      final sniffed = await _sniffAudioType(audioFile);
      final extension = _extensionOf(sniffed, contentType, audioFile.path);
      if (extension == null) {
        AppLogger.instance.warn(
          LogModule.storage,
          '缓存文件不是可识别的音频，跳过归档',
          fields: {'cacheKey': cacheKey, 'path': audioFile.path},
        );
        if (emitEvent) {
          _emit(
            ArchiveTaskEvent(
              title: track.title,
              path: audioFile.path,
              error: '不是可识别的音频',
            ),
          );
        }
        return null;
      }

      final dir = await _resolveDirectory();
      await dir.create(recursive: true);
      final target = await _uniqueTarget(dir, track, extension);

      // 复制到本地音乐库而不是移动：当前播放的 HTTP 流可能还开着这个缓存
      // 文件，移动/改名在 Windows 上会失败；复制一份后写标签，再把代理条目
      // 切到归档文件，缓存副本等读取结束后再删。
      try {
        await audioFile.copy(target.path);
      } catch (e) {
        await _deleteQuietly(target);
        rethrow;
      }

      // 写标签：写失败降级继续——宁可丢标签也不能丢歌。
      final cover = await _loadCover(track.artwork);
      final metadata = tagMetadataOf(
        track,
        coverBytes: cover?.bytes,
        coverMimeType: cover?.mimeType,
      );
      await tryWriteAudioTags(_tagWriter, target.path, metadata);

      // 正在播放的播放器后续 seek 还会请求原来那条 /stream 地址：
      // 先改指向归档文件，再删除缓存副本，避免中间出现 404。
      _proxy.switchToLocalFile(cacheKey, target.path);

      // 入库：先确保曲目存在（拿到本地 id），再追加本地来源。
      int? trackId = track.id;
      if (trackId == null) {
        final saved = await _repo.save(track);
        trackId = saved.track.id;
      }
      if (trackId == null) {
        // 极端情况：入库未返回 id。文件已保存，保留并记录，下次播放会按
        // 原来源重新取链；不删文件，避免用户刚存下的歌凭空消失。
        AppLogger.instance.warn(
          LogModule.storage,
          '归档文件已保存但曲目未拿到本地 id',
          fields: {'cacheKey': cacheKey, 'path': target.path},
        );
        if (emitEvent) {
          _emit(
            ArchiveTaskEvent(
              title: track.title,
              path: target.path,
              error: '曲目未能入库',
            ),
          );
        }
        return ArchiveOutcome._(archivedPath: target.path);
      }
      await _repo.attachLocalSource(
        trackId,
        pluginId: kLocalPluginId,
        sourceId: target.path,
      );

      // 通知播放层刷新内存中的队列 / 当前曲目，让本地来源立刻生效。
      final updated = await _repo.loadTrack(trackId);
      if (updated != null) {
        _proxy.onAudioArchived?.call(cacheKey, updated);
      }

      // 删除缓存副本：正在播放时由代理等读取结束再删。
      unawaited(_proxy.deleteCachedAudioWhenIdle(cacheId));

      AppLogger.instance.info(
        LogModule.storage,
        '音频已归档进本地音乐库',
        fields: {
          'cacheKey': cacheKey,
          'path': target.path,
          'trackId': '$trackId',
          'hasCover': '${cover != null}',
        },
      );
      if (emitEvent) {
        _emit(ArchiveTaskEvent(title: track.title, path: target.path));
      }
      return ArchiveOutcome._(archivedPath: target.path, trackId: trackId);
    } catch (e) {
      // 失败保留缓存：调用方不会删缓存，下次播放仍可命中。同时释放认领
      // 标记，否则同一 cacheId 再也不会触发归档重试。
      _proxy.releaseArchiveClaim(cacheId);
      AppLogger.instance.warn(
        LogModule.storage,
        '边听边存归档失败，保留缓存',
        fields: {'cacheKey': cacheKey, 'kind': describeError(e)},
        exception: e,
      );
      if (emitEvent) {
        _emit(
          ArchiveTaskEvent(
            title: track.title,
            path: audioFile.path,
            error: describeError(e),
          ),
        );
      }
      return null;
    }
  }

  /// 删除文件（失败忽略）。
  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 忽略。
    }
  }

  /// 嗅探音频类型（复用代理同款文件头判定，避免循环依赖直接内联读取）。
  static Future<String?> _sniffAudioType(File file) async {
    try {
      final raf = await file.open();
      try {
        final length = await file.length();
        var offset = 0;
        for (var attempt = 0; attempt < 2; attempt++) {
          if (offset >= length) return null;
          await raf.setPosition(offset);
          final head = await raf.read(12);
          if (head.isEmpty) return null;
          final result = sniffAudioHead(head);
          if (result.type != null) return result.type;
          final skipTo = result.skipTo;
          if (skipTo == null) return null;
          offset = skipTo;
        }
        return null;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  /// 决定归档扩展名：优先按文件内容嗅探，认不出再按 MIME，最后按缓存路径。
  static String? _extensionOf(
    String? sniffedType,
    String? contentType,
    String cachePath,
  ) {
    final type = (sniffedType != null && sniffedType.isNotEmpty)
        ? sniffedType
        : (contentType != null && contentType.isNotEmpty ? contentType : null);
    if (type != null) return audioExtensionOfMime(type);
    final lower = cachePath.toLowerCase();
    if (lower.endsWith('.audio')) return 'mp3';
    return null;
  }

  /// 在目标目录里找一个不重名的文件路径。
  static Future<File> _uniqueTarget(
    Directory dir,
    Track track,
    String extension,
  ) async {
    final baseName = localArchiveFileName(
      title: track.title,
      artist: track.artist,
      extension: extension,
    );
    var candidate = File(p.join(dir.path, baseName));
    if (!await candidate.exists()) return candidate;
    final stem = p.basenameWithoutExtension(baseName);
    for (var i = 1; i < 10000; i++) {
      candidate = File(p.join(dir.path, '$stem ($i).$extension'));
      if (!await candidate.exists()) return candidate;
    }
    // 极端情况下退回时间戳，保证不覆盖已有文件。
    return File(
      p.join(
        dir.path,
        '$stem (${DateTime.now().millisecondsSinceEpoch}).$extension',
      ),
    );
  }

  /// 下载封面字节（只接受 http(s) 且体积合理）。
  static Future<({Uint8List bytes, String mimeType})?> _loadCover(
    String artwork,
  ) async {
    if (!artwork.startsWith('http://') && !artwork.startsWith('https://')) {
      return null;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final request = await client.getUrl(Uri.parse(artwork));
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>().catchError((_) {});
        return null;
      }
      // 封面通常几十到几百 KB，限制 5MB 防止异常大图把标签撑爆。
      const maxBytes = 5 * 1024 * 1024;
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 10))) {
        builder.add(chunk);
        if (builder.length > maxBytes) return null;
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) return null;
      final mime = response.headers.contentType?.mimeType ?? '';
      return (
        bytes: bytes,
        mimeType: mime.isNotEmpty ? mime : guessImageType(artwork),
      );
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}

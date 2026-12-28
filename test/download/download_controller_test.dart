import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/download/application/download_controller.dart';
import 'package:pomelo/features/download/data/download_record_store.dart';
import 'package:pomelo/features/download/domain/download_engine.dart';
import 'package:pomelo/features/download/domain/download_task.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/settings/audio_quality.dart';

/// 内存记录存储（不碰真实文件）。
class _MemoryRecordStore extends DownloadRecordStore {
  _MemoryRecordStore()
    : super(resolveFile: () async => throw StateError('unused'));

  List<DownloadedTrack> records = [];

  @override
  Future<List<DownloadedTrack>> load() async => List.of(records);

  @override
  Future<void> save(List<DownloadedTrack> records) async {
    this.records = List.of(records);
  }
}

/// 可控假引擎：记录调用、模拟并发占用、进度、失败与取消。
class _FakeEngine implements DownloadEngine {
  _FakeEngine();

  bool autoComplete = true;
  bool holdOpen = false;
  int downloadCalls = 0;
  int active = 0;
  int maxActive = 0;
  final List<String> started = [];
  final List<String> discarded = [];
  final List<String> deletedFiles = [];
  final List<({int trackId, String? filePath})> removedSources = [];
  final Map<String, Completer<void>> gates = {};
  final Map<String, void Function(int, int?)> progress = {};
  final List<Object> failQueue = [];
  bool Function()? lastIsCancelled;

  @override
  Future<DownloadArtifact> download({
    required String cacheKey,
    required String cacheId,
    required Track track,
    required AudioQuality quality,
    required void Function(int received, int? total) onProgress,
    required bool Function() isCancelled,
  }) async {
    downloadCalls++;
    started.add(cacheKey);
    progress[cacheKey] = onProgress;
    lastIsCancelled = isCancelled;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (failQueue.isNotEmpty) {
        final error = failQueue.removeAt(0);
        onProgress(0, null);
        throw error;
      }
      if (autoComplete && !holdOpen) {
        onProgress(50, 100);
        onProgress(100, 100);
        return DownloadArtifact(
          trackId: track.id ?? 1,
          filePath: '/archive/${track.title}.mp3',
          sizeBytes: 100,
        );
      }
      // 保持「下载中」：等取消，或等测试放行。
      final gate = gates.putIfAbsent(cacheKey, Completer<void>.new);
      while (!isCancelled()) {
        final done = await Future.any<bool>([
          gate.future.then((_) => true),
          Future<bool>.delayed(const Duration(milliseconds: 5), () => false),
        ]);
        if (done) break;
      }
      if (isCancelled()) throw const DownloadCancelledException();
      onProgress(100, 100);
      return DownloadArtifact(
        trackId: track.id ?? 1,
        filePath: '/archive/${track.title}.mp3',
        sizeBytes: 100,
      );
    } finally {
      active--;
    }
  }

  void release(String cacheKey) {
    final gate = gates.putIfAbsent(cacheKey, Completer<void>.new);
    if (!gate.isCompleted) gate.complete();
  }

  @override
  Future<void> discardPartial(String cacheId) async => discarded.add(cacheId);

  @override
  Future<void> deleteFile(String path) async => deletedFiles.add(path);

  @override
  Future<bool> removeLocalSource(int trackId, {String? filePath}) async {
    removedSources.add((trackId: trackId, filePath: filePath));
    return true;
  }
}

Track trackOf(String id, {String title = ''}) => Track(
  id: int.tryParse(id),
  title: title.isEmpty ? '歌曲$id' : title,
  artists: const ['歌手'],
  trackSources: [TrackSource(id: id, pluginId: 'pm.demo', sourceKey: 'kg')],
);

ProviderContainer _containerWith(_FakeEngine engine, _MemoryRecordStore store) {
  final container = ProviderContainer(
    overrides: [
      downloadEngineProvider.overrideWithValue(engine),
      downloadRecordStoreProvider.overrideWithValue(store),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Future<void> waitFor(bool Function() condition, {int timeoutMs = 3000}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('等待条件超时');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('入队去重、并发上限 3、完成后进入已下载并持久化', () async {
    final engine = _FakeEngine()..holdOpen = true;
    final store = _MemoryRecordStore();
    final container = _containerWith(engine, store);
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    final tracks = [for (var i = 0; i < 5; i++) trackOf('$i')];
    final added = await controller.enqueue(tracks, quality: AudioQuality.high);
    expect(added, 5);
    // 重复入队同一批：全部跳过。
    expect(await controller.enqueue(tracks, quality: AudioQuality.high), 0);

    // 并发上限：只启动 3 个，其余排队。
    await waitFor(() => engine.started.length == 3);
    expect(
      engine.maxActive,
      lessThanOrEqualTo(DownloadController.maxConcurrent),
    );
    final state = container.read(downloadControllerProvider);
    expect(
      state.tasks.where((t) => t.status == DownloadStatus.downloading).length,
      3,
    );
    expect(
      state.tasks.where((t) => t.status == DownloadStatus.queued).length,
      2,
    );

    // 放行一个：队列里下一个自动补位。
    engine.release(engine.started.first);
    await waitFor(() => engine.started.length == 4);
    expect(
      engine.maxActive,
      lessThanOrEqualTo(DownloadController.maxConcurrent),
    );

    // 放行全部。
    for (final t in state.tasks) {
      engine.release(t.cacheKey);
    }
    await waitFor(
      () =>
          container.read(downloadControllerProvider).tasks.isEmpty &&
          container.read(downloadControllerProvider).downloaded.length == 5,
      timeoutMs: 4000,
    );
    final done = container.read(downloadControllerProvider);
    expect(done.downloaded, hasLength(5));
    expect(done.downloaded.map((d) => d.title).toSet(), {
      '歌曲0',
      '歌曲1',
      '歌曲2',
      '歌曲3',
      '歌曲4',
    });
    expect(
      done.downloaded.every((d) => d.quality == AudioQuality.high),
      isTrue,
    );
    expect(store.records, hasLength(5));
  });

  test('进度回调更新 receivedBytes / totalBytes', () async {
    final engine = _FakeEngine()..holdOpen = true;
    final container = _containerWith(engine, _MemoryRecordStore());
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    await controller.enqueue([trackOf('p')], quality: AudioQuality.standard);
    await waitFor(() => engine.progress.isNotEmpty);
    final key = engine.started.single;
    engine.progress[key]!(40, 200);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final task = container.read(downloadControllerProvider).tasks.single;
    expect(task.receivedBytes, 40);
    expect(task.totalBytes, 200);
    expect(task.progress, closeTo(0.2, 0.001));

    engine.release(key);
    await waitFor(
      () => container.read(downloadControllerProvider).downloaded.isNotEmpty,
    );
  });

  test('暂停保留任务并中止请求，继续后重新排队并完成', () async {
    final engine = _FakeEngine()..holdOpen = true;
    final container = _containerWith(engine, _MemoryRecordStore());
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    await controller.enqueue([trackOf('pause')], quality: AudioQuality.low);
    await waitFor(() => engine.started.length == 1);
    final key = engine.started.single;

    controller.pause(key);
    expect(
      container.read(downloadControllerProvider).tasks.single.status,
      DownloadStatus.paused,
    );
    // 引擎收到取消信号并退出。
    await waitFor(() => engine.active == 0);

    controller.resume(key);
    await waitFor(() => engine.started.length == 2);
    expect(
      container.read(downloadControllerProvider).tasks.single.status,
      DownloadStatus.downloading,
    );

    engine.release(key);
    await waitFor(
      () => container.read(downloadControllerProvider).downloaded.isNotEmpty,
    );
    expect(container.read(downloadControllerProvider).tasks, isEmpty);
  });

  test('取消移除任务并丢弃残片', () async {
    final engine = _FakeEngine()..holdOpen = true;
    final container = _containerWith(engine, _MemoryRecordStore());
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    await controller.enqueue([trackOf('cancel')], quality: AudioQuality.low);
    await waitFor(() => engine.started.length == 1);
    final key = engine.started.single;
    await controller.cancel(key);

    expect(container.read(downloadControllerProvider).tasks, isEmpty);
    expect(engine.discarded, [downloadCacheIdOf(key)]);
    await waitFor(() => engine.active == 0);
    // 取消后不会自动重试。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(engine.downloadCalls, 1);
  });

  test('取消先等引擎收尾再删残片（句柄关闭后才删）', () async {
    final engine = _FakeEngine()..holdOpen = true;
    final container = _containerWith(engine, _MemoryRecordStore());
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    await controller.enqueue([trackOf('cancel2')], quality: AudioQuality.low);
    await waitFor(() => engine.started.length == 1);
    final key = engine.started.single;

    final cancelling = controller.cancel(key);
    // 引擎还在退出，残片此刻尚未删除。
    expect(engine.active, 1);
    expect(engine.discarded, isEmpty);

    await cancelling;
    expect(engine.active, 0);
    expect(engine.discarded, [downloadCacheIdOf(key)]);
  });

  test('可重试失败自动退避重试，最终成功', () async {
    final engine = _FakeEngine()
      ..failQueue.addAll([
        const DownloadFailure('网络错误'),
        const DownloadFailure('网络错误'),
      ]);
    final container = _containerWith(engine, _MemoryRecordStore());
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    await controller.enqueue([trackOf('retry')], quality: AudioQuality.high);
    // 第一次失败：进入 failed 并等待自动重试。
    await waitFor(
      () =>
          engine.downloadCalls == 1 &&
          container.read(downloadControllerProvider).tasks.isNotEmpty &&
          container.read(downloadControllerProvider).tasks.single.status ==
              DownloadStatus.failed,
    );
    // 退避后自动重试，直到第 3 次成功。
    await waitFor(
      () => container.read(downloadControllerProvider).downloaded.isNotEmpty,
      timeoutMs: 5000,
    );
    expect(engine.downloadCalls, 3);
    expect(container.read(downloadControllerProvider).tasks, isEmpty);
  });

  test('不可重试失败停在 failed，可手动重试', () async {
    final engine = _FakeEngine()
      ..failQueue.add(const DownloadFailure('不是有效音频', retryable: false));
    final container = _containerWith(engine, _MemoryRecordStore());
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    await controller.enqueue([trackOf('manual')], quality: AudioQuality.high);
    await waitFor(() => engine.downloadCalls == 1);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final task = container.read(downloadControllerProvider).tasks.single;
    expect(task.status, DownloadStatus.failed);
    expect(task.error, '不是有效音频');
    expect(engine.downloadCalls, 1);

    controller.retry(task.cacheKey);
    await waitFor(
      () => container.read(downloadControllerProvider).downloaded.isNotEmpty,
    );
    expect(engine.downloadCalls, 2);
  });

  test('启动时读取已下载记录，删除时移出媒体库并按需删文件', () async {
    final engine = _FakeEngine();
    final store = _MemoryRecordStore()
      ..records = [
        const DownloadedTrack(
          cacheKey: 'k1',
          trackId: 7,
          filePath: '/archive/a.mp3',
          title: '晴天',
          artists: ['周杰伦'],
          quality: AudioQuality.lossless,
          sizeBytes: 1024,
          completedAt: 1,
        ),
        const DownloadedTrack(
          cacheKey: 'k2',
          trackId: 8,
          filePath: '/archive/b.mp3',
          title: '稻香',
          artists: ['周杰伦'],
          quality: AudioQuality.high,
          sizeBytes: 2048,
          completedAt: 2,
        ),
      ];
    final container = _containerWith(engine, store);
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;
    expect(container.read(downloadControllerProvider).downloaded, hasLength(2));

    final first = container.read(downloadControllerProvider).downloaded.first;
    await controller.removeDownloaded(first, deleteFile: false);
    expect(engine.removedSources.single.trackId, 7);
    expect(engine.removedSources.single.filePath, '/archive/a.mp3');
    expect(engine.deletedFiles, isEmpty);
    expect(
      container
          .read(downloadControllerProvider)
          .downloaded
          .map((e) => e.cacheKey),
      ['k2'],
    );
    expect(store.records.map((e) => e.cacheKey), ['k2']);

    final second = container.read(downloadControllerProvider).downloaded.single;
    await controller.removeDownloaded(second, deleteFile: true);
    expect(engine.deletedFiles, ['/archive/b.mp3']);
    expect(container.read(downloadControllerProvider).downloaded, isEmpty);
    expect(store.records, isEmpty);
  });

  test('已下载曲目和纯本地曲目不会重复入队', () async {
    final engine = _FakeEngine();
    final store = _MemoryRecordStore();
    final container = _containerWith(engine, store);
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;

    final track = trackOf('dup');
    await controller.enqueue([track], quality: AudioQuality.high);
    await waitFor(
      () => container.read(downloadControllerProvider).downloaded.isNotEmpty,
    );
    // 同曲目同音质再入队：跳过。
    expect(await controller.enqueue([track], quality: AudioQuality.high), 0);

    // 只有本地来源的曲目：没有可下载来源，跳过。
    final localOnly = Track(
      title: '本地歌曲',
      trackSources: const [
        TrackSource(
          id: '/archive/local.mp3',
          pluginId: 'local',
          originKind: kOriginKindFile,
          originKey: 'local:/archive/local.mp3',
          filePath: '/archive/local.mp3',
        ),
      ],
    );
    expect(hasDownloadableSource(localOnly), isFalse);
    expect(
      await controller.enqueue([localOnly], quality: AudioQuality.high),
      0,
    );
    // 换音质：缓存键不同，允许重新下载。
    expect(
      await controller.enqueue([track], quality: AudioQuality.lossless),
      1,
    );
    await waitFor(
      () => container.read(downloadControllerProvider).downloaded.length == 2,
    );
  });
}

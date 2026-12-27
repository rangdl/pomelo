import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/download/application/download_controller.dart';
import 'package:pomelo/features/download/data/download_record_store.dart';
import 'package:pomelo/features/download/domain/download_engine.dart';
import 'package:pomelo/features/download/domain/download_task.dart';
import 'package:pomelo/features/download/presentation/downloads_screen.dart';
import 'package:pomelo/features/plugins/presentation/track_list_view.dart';
import 'package:pomelo/features/plugins/presentation/track_more.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/settings/audio_quality.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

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

class _FakeEngine implements DownloadEngine {
  _FakeEngine({this.holdOpen = false});

  bool holdOpen;
  final List<String> started = [];
  final List<AudioQuality> qualities = [];
  final List<String> discarded = [];
  final List<String> deletedFiles = [];
  final List<int> removedTrackIds = [];
  final Map<String, Completer<void>> gates = {};

  @override
  Future<DownloadArtifact> download({
    required String cacheKey,
    required String cacheId,
    required Track track,
    required AudioQuality quality,
    required void Function(int received, int? total) onProgress,
    required bool Function() isCancelled,
  }) async {
    started.add(cacheKey);
    qualities.add(quality);
    if (!holdOpen) {
      onProgress(50, 100);
      onProgress(100, 100);
      return DownloadArtifact(
        trackId: track.id ?? 1,
        filePath: '/archive/${track.title}.mp3',
        sizeBytes: 100,
      );
    }
    onProgress(30, 100);
    final gate = gates.putIfAbsent(cacheKey, Completer<void>.new);
    if (gate.isCompleted) {
      return DownloadArtifact(
        trackId: track.id ?? 1,
        filePath: '/archive/${track.title}.mp3',
        sizeBytes: 100,
      );
    }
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
  }

  @override
  Future<void> discardPartial(String cacheId) async => discarded.add(cacheId);

  @override
  Future<void> deleteFile(String path) async => deletedFiles.add(path);

  @override
  Future<bool> removeLocalSource(int trackId, {String? filePath}) async {
    removedTrackIds.add(trackId);
    return false;
  }
}

Track trackOf(String id) => Track(
  title: '歌曲$id',
  artists: const ['歌手'],
  trackSources: [TrackSource(id: id, pluginId: 'pm.demo', sourceKey: 'kg')],
);

Future<ProviderContainer> _pumpWithScope(
  WidgetTester tester, {
  required Widget home,
  required _FakeEngine engine,
  required _MemoryRecordStore store,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final container = ProviderContainer(
    overrides: [
      downloadEngineProvider.overrideWithValue(engine),
      downloadRecordStoreProvider.overrideWithValue(store),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        builder: (context, child) => AppResponsiveScope(
          tierOverride: DeviceTier.mobile,
          bandOverride: WidthBand.xs,
          child: TopToastHost(child: child ?? const SizedBox.shrink()),
        ),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

class _MenuHost extends ConsumerWidget {
  const _MenuHost({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      body: Center(
        child: TextButton(
          onPressed: () => showTrackContextMenu(context, ref, track),
          child: const Text('打开菜单'),
        ),
      ),
    );
  }
}

void main() {
  setUp(() {
    toastification.managers.clear();
  });

  tearDown(() {
    TopToast.dismiss();
  });

  /// 提示带自动关闭计时器：结束前收起并等动画走完，避免 Timer 泄漏。
  Future<void> dismissToast(WidgetTester tester) async {
    TopToast.dismiss();
    await tester.pumpAndSettle();
  }

  testWidgets('歌单/专辑列表「下载」弹出音质选择并加入队列', (tester) async {
    final engine = _FakeEngine();
    final store = _MemoryRecordStore();
    final tracks = [trackOf('1'), trackOf('2')];
    final container = await _pumpWithScope(
      tester,
      engine: engine,
      store: store,
      home: Scaffold(
        body: TrackListView(
          loader: (page) async =>
              (data: page == 1 ? tracks : <Track>[], isEnd: true),
        ),
      ),
    );

    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(find.text('下载 2 首'), findsOneWidget);
    expect(find.text('高品'), findsOneWidget);

    await tester.tap(find.text('标准'));
    await tester.pumpAndSettle();
    expect(engine.started, hasLength(2));
    expect(engine.qualities, everyElement(AudioQuality.standard));
    final state = container.read(downloadControllerProvider);
    expect(state.downloaded, hasLength(2));
    expect(store.records, hasLength(2));
    await dismissToast(tester);
  });

  testWidgets('曲目长按菜单包含「下载」入口', (tester) async {
    final engine = _FakeEngine();
    final store = _MemoryRecordStore();
    await _pumpWithScope(
      tester,
      engine: engine,
      store: store,
      home: _MenuHost(track: trackOf('menu')),
    );

    await tester.tap(find.text('打开菜单'));
    await tester.pumpAndSettle();
    expect(find.text('下载'), findsOneWidget);

    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(find.text('下载音质'), findsOneWidget);
    expect(find.text('无损'), findsOneWidget);
    await tester.tap(find.text('高品'));
    await tester.pumpAndSettle();
    expect(engine.started, hasLength(1));
    expect(engine.qualities.single, AudioQuality.high);
    await dismissToast(tester);
  });

  testWidgets('已下载页展示队列进度、暂停/继续与删除', (tester) async {
    final engine = _FakeEngine(holdOpen: true);
    final store = _MemoryRecordStore()
      ..records = [
        const DownloadedTrack(
          cacheKey: 'old-key',
          trackId: 9,
          filePath: '/archive/旧歌.mp3',
          title: '旧歌',
          artists: ['歌手'],
          quality: AudioQuality.lossless,
          sizeBytes: 2048,
          completedAt: 1,
        ),
      ];
    final container = await _pumpWithScope(
      tester,
      engine: engine,
      store: store,
      home: const DownloadsScreen(),
    );
    final controller = container.read(downloadControllerProvider.notifier);
    await controller.recordsLoaded;
    await controller.enqueue([trackOf('1')], quality: AudioQuality.high);
    await tester.pumpAndSettle();

    // 队列项：进度 + 暂停按钮。
    expect(find.textContaining('歌曲1'), findsOneWidget);
    expect(find.textContaining('下载中'), findsOneWidget);
    expect(find.byTooltip('暂停'), findsOneWidget);

    await tester.tap(find.byTooltip('暂停'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已暂停'), findsOneWidget);
    expect(find.byTooltip('继续'), findsOneWidget);

    await tester.tap(find.byTooltip('继续'));
    await tester.pumpAndSettle();
    expect(find.textContaining('下载中'), findsOneWidget);

    // 测试结束前取消进行中的任务，让假引擎的轮询计时器退出。
    final activeKey = container
        .read(downloadControllerProvider)
        .tasks
        .single
        .cacheKey;

    // 已下载项展示 + 删除（同时删文件）。
    expect(find.text('旧歌'), findsOneWidget);
    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除下载'), findsOneWidget);
    await tester.tap(find.text('同时删除文件'));
    await tester.pumpAndSettle();

    expect(find.text('旧歌'), findsNothing);
    expect(engine.removedTrackIds, [9]);
    expect(engine.deletedFiles, ['/archive/旧歌.mp3']);
    expect(store.records, isEmpty);

    // 取消会先等引擎收尾再删残片：先发取消（同步生效），pump 推进假计时器
    // 让引擎退出，再等取消完成。
    final cancelling = controller.cancel(activeKey);
    await tester.pump(const Duration(milliseconds: 30));
    await cancelling;
    await dismissToast(tester);
  });
}

import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/library/data/lyric_repository.dart';
import 'package:pomelo/features/playback/data/audio_player_service.dart';
import 'package:pomelo/features/playback/presentation/playback_providers.dart';
import 'package:pomelo/features/plugins/presentation/library_providers.dart';
import 'package:pomelo/features/settings/presentation/playback_settings_screen.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/settings/settings_store.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _FakeAudioPlayer implements AudioPlayerService {
  @override
  Stream<double> get volumeStream => const Stream<double>.empty();

  @override
  Stream<double> get speedStream => const Stream<double>.empty();

  @override
  double get volume => 80;

  @override
  double get speed => 1;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FixedNowPlaying extends NowPlaying {
  _FixedNowPlaying(this.item);

  final Track item;

  @override
  Track? build() => item;
}

/// 播放设置页的「歌词时间偏移 / 仅本曲」入口：展示叠加后的生效值，
/// 调整「仅本曲」后写入 lyrics.offset_ms。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late SettingsStore store;
  late LibraryDatabase db;

  setUp(() async {
    toastification.managers.clear();
    tmp = await Directory.systemTemp.createTemp('pomelo_track_offset_ui');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    store = await SettingsStore.open();
    db = LibraryDatabase.memory();
  });

  tearDown(() async {
    TopToast.dismiss();
    await db.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  testWidgets('偏移设置显示「仅本曲」，点步进写 DB 并与全局叠加显示', (tester) async {
    await db
        .into(db.tracks)
        .insert(
          TracksCompanion.insert(
            id: const Value(1),
            uid: 'track-1',
            title: '晴天',
            createdAt: 1,
            updatedAt: 1,
          ),
        );
    await LyricRepository(db).saveLyric(
      1,
      format: 'lrc',
      content: '[00:00.00]晴天',
      source: 'manual',
      offsetMs: 300,
    );
    final track = const Track(id: 1, title: '晴天');

    tester.view.physicalSize = const Size(500, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          libraryDatabaseProvider.overrideWithValue(db),
          audioPlayerProvider.overrideWithValue(_FakeAudioPlayer()),
          nowPlayingProvider.overrideWith(() => _FixedNowPlaying(track)),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            bandOverride: WidthBand.xs,
            child: TopToastHost(child: child ?? const SizedBox.shrink()),
          ),
          home: const PlaybackSettingsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('仅本曲'), findsOneWidget);
    expect(find.text('仅对「晴天」生效，与全局偏移叠加'), findsOneWidget);
    expect(find.text('全局偏移 · 当前实际生效 +0.3 秒'), findsOneWidget);

    await tester.tap(find.byTooltip('仅本曲增大'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(await LyricRepository(db).activeOffsetMs(1), 400);
    expect(find.text('全局偏移 · 当前实际生效 +0.4 秒'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

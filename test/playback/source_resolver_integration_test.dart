import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/library/data/database.dart';
import 'package:pomelo/features/playback/application/source_resolver.dart';
import 'package:pomelo/features/plugins/data/plugin_repository.dart';
import 'package:pomelo/features/plugins/runtime/plugin_worker.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';
import 'package:pomelo/shared/settings/audio_quality.dart';

/// 取链降级与错误保留（依赖 QuickJS 原生库，属集成测试）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LibraryDatabase db;
  late PluginRepository repo;
  late ProviderContainer container;
  late SourceResolver resolver;

  setUp(() async {
    db = LibraryDatabase.memory();
    PluginRepository.attachDatabase(db);
    PluginRepository.resetInstance();
    repo = await PluginRepository.open();
    container = ProviderContainer();
    resolver = container.read(Provider((ref) => SourceResolver(ref)));
  });

  tearDown(() async {
    container.dispose();
    PluginRepository.resetInstance();
    await db.close();
  });

  test('第一档鉴权失败后不重试、不再降档，原样抛出 AUTH_REQUIRED', () async {
    const source = r'''
let calls = 0;
module.exports = {
  platform: 'auth-resolve',
  version: '1.0.0',
  sourceKeys: ['kw'],
  getMediaSource: async () => {
    calls += 1;
    if (calls === 1) {
      const e = new Error('请先登录');
      e.code = 'AUTH_REQUIRED';
      throw e;
    }
    return null;
  },
};
''';
    final plugin = await repo.install(source, fallbackName: 'auth-resolve');
    final track = Track(
      title: '歌',
      artists: const ['歌手'],
      trackSources: [
        TrackSource(
          id: 't1',
          pluginId: plugin.id,
          sourceKey: 'kw',
          raw: const {'id': 't1'},
        ),
      ],
    );

    await expectLater(
      resolver.resolveWith(plugin, track, AudioQuality.high),
      throwsA(
        predicate<Object>(
          (e) =>
              e is PluginCallException &&
              e.code == 'AUTH_REQUIRED' &&
              '$e'.contains('请先登录'),
          '应保留原始 AUTH_REQUIRED，而不是被重试/降档抹成通用错误',
        ),
      ),
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}

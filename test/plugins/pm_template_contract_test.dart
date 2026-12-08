import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pomelo/features/plugins/domain/plugin_definition.dart';
import 'package:pomelo/features/plugins/runtime/pomelo_plugin_runtime.dart';
import 'package:pomelo/shared/models/track.dart';
import 'package:pomelo/shared/models/track_source.dart';

/// PM 模板契约测试：用真实运行时加载 `packages/pomelo-plugin/dist/plugin.js`。
///
/// 前置条件：先在 packages/pomelo-plugin 下执行 `npm run build`。
/// CI 顺序：`npm ci → npm run build → flutter test`。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 模板项目是独立仓库：未检出或未构建时跳过，避免主仓库 CI 失败。
  final templateReady = File('packages/pomelo-plugin/dist/plugin.js')
      .existsSync();

  late HttpServer server;

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/search':
          response.write(
            jsonEncode({
              'items': [
                {
                  'id': '1',
                  'title': '歌名',
                  'artists': ['歌手'],
                  'duration': 240,
                },
              ],
              'hasMore': false,
            }),
          );
        case '/url':
          response.write(
            jsonEncode({'url': 'https://mock/a.mp3', 'quality': '320k'}),
          );
        case '/lyric':
          response.write(jsonEncode({'lyric': '[00:00.00] 歌词'}));
        default:
          response.write(jsonEncode({'items': [], 'hasMore': false}));
      }
      await response.close();
    });
  });

  tearDownAll(() => server.close(force: true));

  test('PM 模板：声明解析、搜索、取链、歌词', () async {
    final source = File('packages/pomelo-plugin/dist/plugin.js')
        .readAsStringSync();
    final rt = await PomeloPluginRuntime.create();
    addTearDown(rt.dispose);

    final loaded = await rt.loadPlugin(
      source,
      name: 'template',
      userVariables: {'baseUrl': 'http://127.0.0.1:${server.port}'},
    );

    expect(loaded.isPm, isTrue);
    expect(loaded.isLxCompat, isFalse);
    expect(rt.format, 'pm');
    expect(loaded.format, 'pm');

    final definition = PomeloDefinition.from(
      loaded,
      hostVersion: PomeloPluginRuntime.hostVersion,
    );
    expect(definition.id, pmPluginId('示例音源', 'pomelo'));
    expect(definition.apiVersion, '2.0.0');
    expect(definition.capabilities, contains('search'));
    expect(definition.capabilities, contains('playback'));
    expect(definition.permissions, contains('network'));
    expect(definition.sources.single.key, 'demo');
    expect(definition.sources.single.isShared, isTrue);
    expect(definition.searchTypes, contains('music'));
    expect(definition.settingsSchema.length, 3);

    final search = await rt.search('测试');
    expect(search.data, isA<List>());
    expect((search.data.first as Track).title, '歌名');

    final media = await rt.getMediaSource(
      Track(
        id: '1',
        title: '1',
        trackSources: [
          TrackSource(id: '1', raw: {'id': '1'}),
        ],
      ),
      '320k',
    );
    expect(media, isNotNull);
    expect(media!.url, 'https://mock/a.mp3');

    final lyric = await rt.getLyric(
      Track(
        id: '1',
        title: '1',
        trackSources: [
          TrackSource(id: '1', raw: {'id': '1'}),
        ],
      ),
    );
    expect(lyric!.content, contains('[00:00.00]'));
  }, skip: templateReady ? null : '模板项目未检出或未构建');
}

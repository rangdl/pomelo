import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 架构分层约束的机器校验。
///
/// 规则写在 [ARCHITECTURE.md] 与 [AGENTS.md] 里，靠人审容易缓慢失守；
/// 这里把最容易退化的几条变成 CI 门槛。新增规则时**先写测试再接代码**，
/// 这样违规会在引入的那次提交就被挡下，而不是等到下一次重构才被发现。
///
/// 只解析源码文本里的 import 语句，不启动分析器：够用、快、零依赖。
void main() {
  final libDir = Directory('lib');
  final dartFiles = libDir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'))
      // 生成代码（drift 的 *.g.dart）不是人写的分层代码：里面会有
      // `TrackSourcesCompanion.raw` 这类与 Track.raw 同名的字段，
      // 按文本匹配会误伤。分层规则只检查手写源码。
      .where((f) => !f.path.endsWith('.g.dart'))
      .toList();

  /// 在 `lib/` 内的相对路径（不含 `lib/` 前缀）。
  String relPath(File file) => file.path.replaceFirst(RegExp(r'^lib/'), '');

  /// 解析一个文件的所有相对 import 并规范化成 `lib/` 内的路径。
  ///
  /// 包内自引用（`package:pomelo/...`）与相对路径都会归一，
  /// 否则同一处违规可以换一种写法绕过检查。
  List<String> importsOf(File file) {
    final uri = file.uri;
    return RegExp(r"^\s*import\s+'([^']+)'", multiLine: true)
        .allMatches(file.readAsStringSync())
        .map((m) => m.group(1)!)
        .map<String?>((raw) {
          if (raw.startsWith('package:pomelo/')) {
            return raw.substring('package:pomelo/'.length);
          }
          if (raw.startsWith('package:')) return null;
          if (raw.startsWith('dart:')) return null;
          return uri
              .resolve(raw)
              .toFilePath()
              .replaceFirst(RegExp(r'^lib/'), '');
        })
        .whereType<String>()
        .toList();
  }

  /// 某个目录（含子目录）下所有 dart 文件的依赖边。
  List<({String from, String to})> depsFrom(String dirPrefix) {
    return [
      for (final file in dartFiles)
        if (relPath(file).startsWith(dirPrefix))
          for (final dep in importsOf(file)) (from: relPath(file), to: dep),
    ];
  }

  void expectNoDependency({
    required String from,
    required String to,
    required String message,
  }) {
    final violations = depsFrom(from).where((d) => d.to.startsWith(to)).toList()
      ..sort((a, b) => a.from.compareTo(b.from));
    expect(
      violations.map((v) => '${v.from} -> ${v.to}').toList(),
      isEmpty,
      reason: message,
    );
  }

  const features = [
    'backup',
    'dlna',
    'filesource',
    'home',
    'library',
    'playback',
    'plugins',
    'search',
    'settings',
  ];

  group('分层依赖方向', () {
    test('shared/ 不得依赖 features/（底座不能反向依赖业务）', () {
      expectNoDependency(
        from: 'shared/',
        to: 'features/',
        message:
            'shared/ 是跨 feature 的底座，反向依赖会让任何 feature 都变成'
            '「shared 的依赖」，导致复用封面等通用组件时必须引入整个播放模块。',
      );
    });

    test('domain/ 不得依赖 presentation/ 或 application/（业务模型保持纯净）', () {
      for (final feature in features) {
        expectNoDependency(
          from: 'features/$feature/domain/',
          to: 'features/$feature/presentation/',
          message:
              'features/$feature 的 domain 层反向依赖 presentation：'
              '状态该下沉到 domain 或抽成接口，而不是让模型读 UI 的 provider。',
        );
        expectNoDependency(
          from: 'features/$feature/domain/',
          to: 'features/$feature/application/',
          message: 'features/$feature 的 domain 层不得依赖 application 层。',
        );
      }
    });

    test('data/ 不得依赖 presentation/ 或 application/', () {
      for (final feature in features) {
        expectNoDependency(
          from: 'features/$feature/data/',
          to: 'features/$feature/presentation/',
          message: 'features/$feature 的 data 层不得依赖 presentation 层。',
        );
        expectNoDependency(
          from: 'features/$feature/data/',
          to: 'features/$feature/application/',
          message: 'features/$feature 的 data 层不得依赖 application 层。',
        );
      }
    });
  });

  group('插件边界', () {
    test('只有 features/plugins/compat/ 可以读写 Track.raw', () {
      /// `raw` 是插件原始条目的透传口，按硬规则只能由兼容层碰。
      ///
      /// 匹配任意 `xxx.raw` 访问，只放过两类：
      /// - `shared/models/` 里的字段声明与 `copyWith`；
      /// - `features/plugins/compat/` 兼容层本身。
      ///
      /// LX 兼容层的 `resp.raw` 是暴露给脚本的响应体字段（LX API 的一部分），
      /// 与 `Track.raw` 无关，按行显式豁免而不是把正则收窄成变量白名单。
      final rawAccess = RegExp(r'\.raw\b');

      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (path.startsWith('shared/models/')) continue;
        if (path.startsWith('features/plugins/compat/')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.trimLeft().startsWith('//')) continue;
          if (line.contains('resp.raw')) continue;
          if (rawAccess.hasMatch(line)) {
            violations.add('$path:${i + 1}  ${line.trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason:
            'UI / 播放 / 存储层直接读写 Track.raw 会绕过兼容层，'
            '插件格式一变就散落各处。请把取值逻辑收进 features/plugins/compat/。',
      );
    });

    test('runtime/ 不得依赖宿主 UI（presentation/）', () {
      expectNoDependency(
        from: 'features/plugins/runtime/',
        to: 'features/plugins/presentation/',
        message: '插件运行时跑在独立 isolate，不应知道宿主界面层的存在。',
      );
    });

    test('回调服务 isolate 不得调用阻塞 invoke（死锁守卫 R1/R3）', () {
      // 引擎线程在同步 call 上等回调服务回复；回调服务若同步调 invoke，
      // 两边互等直接死锁。这里用文本规则把它钉死。
      final file = File(
        'lib/features/plugins/runtime/engine/bridge_isolate.dart',
      );
      expect(file.existsSync(), isTrue, reason: '回调服务 isolate 文件不存在');
      final source = file.readAsStringSync();
      expect(
        source.contains('PomeloEngine.invoke('),
        isFalse,
        reason: '回调服务 isolate 不得调用阻塞的 PomeloEngine.invoke。',
      );
      expect(
        source.contains('PomeloEngine.create('),
        isFalse,
        reason: '回调服务 isolate 不得创建引擎（只做非阻塞回复）。',
      );
      expect(
        source.contains('native_js_runtime.dart'),
        isFalse,
        reason: '回调服务 isolate 不得依赖调用方运行时。',
      );
    });

    test('filesource 的 data/domain 不得依赖 plugins/（文件源是宿主内置层）', () {
      expectNoDependency(
        from: 'features/filesource/data/',
        to: 'features/plugins/',
        message:
            '文件源层是宿主内置的文件协议层，数据/领域层不依赖插件体系；'
            '文件源与插件来源在 track_sources 中并列，由播放/入库层统一处理。',
      );
      expectNoDependency(
        from: 'features/filesource/domain/',
        to: 'features/plugins/',
        message: '文件源领域模型是纯领域接口，不应依赖插件体系。',
      );
    });

    test(
      'presentation/application/domain 不得直接读写 track_sources.payload_json',
      () {
        // `payload_json` 是插件原始条目，按硬规则只由存储/兼容层搬运与解读；
        // UI 与播放层需要条目内容时走 compat 适配函数。
        final access = RegExp(r'\.payloadJson\b|payload_json');
        final violations = <String>[];
        for (final file in dartFiles) {
          final path = relPath(file);
          if (!path.startsWith('features/')) continue;
          if (path.contains('/data/')) continue;
          final lines = file.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i];
            if (line.trimLeft().startsWith('//')) continue;
            if (access.hasMatch(line)) {
              violations.add('$path:${i + 1}  ${line.trim()}');
            }
          }
        }
        expect(
          violations,
          isEmpty,
          reason:
              'UI / 播放 / 领域层直接读 payload_json 会绕过兼容层；'
              '请改用 features/plugins/compat/ 提供的适配函数。',
        );
      },
    );
  });

  group('页面底部留白', () {
    /// 页面级滚动容器必须避开底部浮层（迷你播放胶囊 / 导航胶囊）。
    ///
    /// 浮层是叠在内容之上的，不占布局高度：页面自己不留白，最后一行就会
    /// 被压住、滚不上来。之前各页面各写各的——多数写死 150、日志页写 16，
    /// 导致有的页面底部一大片空白、有的滚不出来。
    ///
    /// 规则：**页面文件里的滚动容器，必须使用 `pageBottomPadding`**。
    /// 弹层（`showAppModal` / `showModalBottomSheet`）与内嵌组件不算页面，
    /// 不在此列——它们由调用方或父级负责留白。
    test('页面级滚动容器必须用 pageBottomPadding 留出底部空间', () {
      /// 页面级滚动容器的特征：出现在 `Scaffold` 直接/间接 body 里，
      /// 且是纵向滚动的列表类组件。
      final scrollable = RegExp(
        r'\b(ListView|ListView\.builder|ListView\.separated|'
        r'SingleChildScrollView|CustomScrollView|GridView|GridView\.builder|'
        r'ReorderableListView\.builder)\b',
      );
      // 这些文件里的滚动容器是弹层或内嵌组件，不承担页面留白职责。
      const excluded = <String>[
        // 弹层：内容由弹层自身的约束管理。
        'features/plugins/presentation/track_more.dart',
        'features/plugins/presentation/plugin_install_flow.dart',
        'features/plugins/presentation/plugin_login_dialog.dart',
        'features/playback/presentation/queue_panel.dart',
        'features/playback/presentation/lyric_picker_dialog.dart',
        'features/dlna/presentation/dlna_device_sheet.dart',
        // 内嵌组件：由所在页面统一留白。
        'features/home/presentation/home_sections.dart',
        'features/home/presentation/cover_grid.dart',
        'features/plugins/presentation/plugin_list_widgets.dart',
        // 歌词区：高度由播放页布局决定，不参与页面滚动。
        'features/playback/presentation/lyric_scroll_view.dart',
      ];

      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (!path.startsWith('features/')) continue;
        if (!path.contains('/presentation/')) continue;
        if (excluded.contains(path)) continue;
        // 设置首页等使用 pagePaddingFor 的历史写法同样合规。
        final source = file.readAsStringSync();
        if (!scrollable.hasMatch(source)) continue;
        if (source.contains('pageBottomPadding') ||
            source.contains('pagePaddingFor')) {
          continue;
        }
        violations.add(path);
      }

      expect(
        violations,
        isEmpty,
        reason:
            '这些页面的滚动容器没有避开底部播放胶囊/导航胶囊，最后一行会被'
            '压住。请用 `pageBottomPadding(context, ref, hasNavigation: ...)` '
            '作为 padding.bottom（一级页面传 true，二级页面不传）。',
      );
    });

    test('页面不得再使用写死的底部留白常量', () {
      // 写死 150 不会随导航胶囊高度变化：用户把胶囊调高后最后一行又被压住。
      // 统一走 pageBottomPadding 之后，这两个常量不应再出现在页面代码里。
      final banned = RegExp(
        r'\b(AppSpacing\.floatingPlayerInset|AppSpacing\.pagePadding)\b',
      );
      final violations = <String>[];
      for (final file in dartFiles) {
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.trimLeft().startsWith('//')) continue;
          if (banned.hasMatch(line)) {
            violations.add('${relPath(file)}:${i + 1}  ${line.trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason:
            '写死的底部留白不随导航胶囊高度与安全区变化。'
            '请用 `pageBottomPadding`（见 lib/shared/ui/page_bottom_inset.dart）。',
      );
    });
  });

  group('全局约束', () {
    test('不得使用 StateProvider（Riverpod 3 已移除，统一用 NotifierProvider）', () {
      final violations = <String>[];
      for (final file in dartFiles) {
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (RegExp(r'\bStateProvider\b').hasMatch(lines[i])) {
            violations.add('${relPath(file)}:${i + 1}  ${lines[i].trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason: '状态统一用 Riverpod 3 的 NotifierProvider。',
      );
    });

    test('取链失败计数完全在代理层，播放层不得引用计数 API', () {
      // 取链失败计数（连续失败达到上限停播）完全由代理层判定：
      // 代理拿到播放链接并拿到上游可读数据流即视为取链成功，失败由代理
      // 自己累计。播放器只管播放，不参与取链成败，也不上报任何计数事实。
      //
      // 历史上播放层曾在 _onPlaybackAdvanced 里调 notePlaybackSucceeded，
      // 把「位置推进」当成取链成功的信号；按新语义已删除这两个 API。
      final source = File(
        'lib/features/playback/application/playback_orchestrator.dart',
      ).readAsStringSync();
      for (final name in ['notePlaybackFailed', 'notePlaybackSucceeded']) {
        expect(
          RegExp('\\b$name\\b').hasMatch(source),
          isFalse,
          reason:
              '播放层不得引用取链失败计数 API（$name）；'
              '取链成败完全由代理层判定。',
        );
      }
      // 门面文件同样不得引入计数 API。
      final facadeSource = File(
        'lib/features/playback/application/player_actions.dart',
      ).readAsStringSync();
      for (final name in ['notePlaybackFailed', 'notePlaybackSucceeded']) {
        expect(
          RegExp('\\b$name\\b').hasMatch(facadeSource),
          isFalse,
          reason: '播放门面不得引用取链失败计数 API（$name）。',
        );
      }
      final proxySources = [
        File('lib/features/playback/data/media_proxy_server.dart'),
        ...Directory('lib/features/playback/data/media_proxy')
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart')),
      ];
      for (final file in proxySources) {
        final proxySource = file.readAsStringSync();
        for (final name in ['notePlaybackFailed', 'notePlaybackSucceeded']) {
          expect(
            RegExp('\\b$name\\b').hasMatch(proxySource),
            isFalse,
            reason: '代理层已改为自行判定取链成败，不应再保留播放器上报入口（$name）。',
          );
        }
      }
      // 取链成功清零必须在代理层出现，且位于「上游可读流已就绪」的位置。
      expect(
        proxySources.any(
          (f) =>
              RegExp(r'_markResolveSucceeded\(').hasMatch(f.readAsStringSync()),
        ),
        isTrue,
        reason: '代理层需要保留取链成功清零入口。',
      );
    });

    test('播放流程不许等取链、不许在 open 之后确认加载', () {
      // ARCHITECTURE.md §6.5 / docs/pitfalls.md §16。
      //
      // 点播放只做三步：构造代理地址 → 交给 mpv → 结束。
      // 这两类代码都真实出现过，并且都上过真机才被发现：
      //   - `await prefetchAudio()` 让播放流程等取链，界面已切歌还在等；
      //   - `_openAndVerify` 打开后等 2.5 秒「确认时长」，超时判据是
      //     `player.playing`，而它在 mpv 根本没拉流时同样是 true，
      //     于是失败被当成成功、界面永远转圈。
      final source = File(
        'lib/features/playback/application/playback_orchestrator.dart',
      ).readAsStringSync();

      // 先剥掉注释再检查：文件里有多处文档在描述「不许 await prefetchAudio」，
      // 不剥离会把说明文字本身当成违规代码。
      final code = source
          .split('\n')
          .where((line) {
            final t = line.trimLeft();
            return !t.startsWith('//') && !t.startsWith('///');
          })
          .join('\n');

      expect(
        RegExp(r'\bawait\b\s+\w+\.prefetchAudio\(').hasMatch(code),
        isFalse,
        reason:
            '不许 await 取链：prefetchAudio 只能是 unawaited(...)。'
            '慢音源会把播放流程拖到几十秒，而界面早已切成新歌。',
      );

      final forbidden = <String>[
        '_openAndVerify',
        '_waitForDuration',
        'waitForPlayerInitialization',
      ];
      for (final name in forbidden) {
        expect(
          RegExp('\\b$name\\b').hasMatch(source),
          isFalse,
          reason:
              '「打开后再确认加载」这套已经删掉了，不要加回来（$name）。'
              '引擎准备好与否由引擎自己的状态表达，播放层不轮询、不重开。',
        );
      }

      // 取链被 await 的另一种写法：直接等 resolver.resolve 再 open。
      // 代理路径上不允许（直连回退路径是唯一例外，它没有代理那一层）。
      final proxyBranch = RegExp(
        r"if \(proxy != null && _planner\.canProxyTrack\(item\)\) \{[\s\S]*?\n    \}",
      ).firstMatch(source)?.group(0);
      expect(proxyBranch, isNotNull, reason: '找不到代理路径分支，测试需要同步更新。');
      expect(
        RegExp(r'await\s+(resolver|_resolver)\.resolve\(')
            .hasMatch(proxyBranch!),
        isFalse,
        reason: '代理路径不许自己取链——取链发生在代理的 HTTP 请求里。',
      );
    });

    test('搜索页的类型标签不得包含 lyric', () {
      // 歌词搜索返回的是 LyricCandidate，不是 Track；放在搜索页的「单曲列表」
      // 里会被 whereType<Track>() 全部过滤掉，变成一个永远为空的标签页。
      // 歌词版本选择走播放页的歌词来源按钮。
      final source = File('lib/features/search/presentation/search_view.dart')
          .readAsStringSync();
      expect(
        RegExp(r"\('lyric',\s*'").hasMatch(source),
        isFalse,
        reason: '搜索页不要提供 lyric 标签，它只会渲染出空列表。',
      );
    });

    test('页面层不得裸比较 MediaQuery 尺寸（断点只能来自 responsive_kit）', () {
      final pattern = RegExp(
        r'MediaQuery\.(sizeOf|size)\b|MediaQuery\.of\([\w.]*\)\.size\b',
      );
      final violations = <String>[];
      for (final file in dartFiles) {
        final path = relPath(file);
        if (path == 'shared/layout/window_class.dart') continue;
        if (path.startsWith('shared/responsive/')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (pattern.hasMatch(lines[i])) {
            violations.add('$path:${i + 1}  ${lines[i].trim()}');
          }
        }
      }
      expect(
        violations,
        isEmpty,
        reason:
            '断点只从 responsive_kit 来：用 ResponsiveBuilder / BandBuilder / '
            'context.tier / context.band，不要自己量窗口宽度。',
      );
    });
  });
}

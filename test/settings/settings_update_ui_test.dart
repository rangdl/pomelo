import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pomelo/features/settings/application/app_update_controller.dart';
import 'package:pomelo/features/settings/data/app_update_repository.dart';
import 'package:pomelo/features/settings/domain/app_release.dart';
import 'package:pomelo/features/settings/presentation/settings_screen.dart';
import 'package:pomelo/shared/responsive/app_responsive.dart';
import 'package:pomelo/shared/settings/auto_check_update.dart';
import 'package:pomelo/shared/settings/settings_store.dart';
import 'package:pomelo/shared/widgets/top_toast.dart';
import 'package:toastification/toastification.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _FakeUpdateRepository implements AppUpdateRepository {
  _FakeUpdateRepository(this._fetch);

  final Future<AppRelease> Function() _fetch;

  @override
  Future<AppRelease> fetchLatestRelease() => _fetch();

  @override
  Uri get latestReleaseUri => Uri.parse('https://example.invalid/latest');

  @override
  Duration get connectTimeout => Duration.zero;

  @override
  Duration get readTimeout => Duration.zero;
}

AppRelease _newerRelease() => AppRelease(
  tagName: 'v0.17.0',
  version: '0.17.0',
  title: 'Pomelo 0.17.0',
  notes: '修复播放队列偶发重复的问题',
  pageUrl: 'https://github.com/rangdl/pomelo/releases/tag/v0.17.0',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late SettingsStore store;

  setUp(() async {
    toastification.managers.clear();
    tmp = await Directory.systemTemp.createTemp('pomelo_settings_update_ui');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    store = await SettingsStore.open();
    PackageInfo.setMockInitialValues(
      appName: 'pomelo',
      packageName: 'io.github.rangdl.pomelo',
      version: '0.16.1',
      buildNumber: '65',
      buildSignature: '',
    );
  });

  tearDown(() async {
    TopToast.dismiss();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> pumpSettings(
    WidgetTester tester,
    AppUpdateRepository repo,
  ) async {
    tester.view.physicalSize = const Size(500, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          appUpdateRepositoryProvider.overrideWithValue(repo),
        ],
        child: MaterialApp(
          builder: (context, child) => AppResponsiveScope(
            tierOverride: DeviceTier.mobile,
            bandOverride: WidthBand.xs,
            child: TopToastHost(child: child ?? const SizedBox.shrink()),
          ),
          home: const SettingsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// 提示带自动关闭计时器，结束前收起并等动画走完，避免 Timer 泄漏报错。
  Future<void> dismissToast(WidgetTester tester) async {
    TopToast.dismiss();
    await tester.pumpAndSettle();
  }

  testWidgets('有新版时弹出更新弹层，展示版本号、更新说明与下载链接', (tester) async {
    final repo = _FakeUpdateRepository(() async => _newerRelease());
    await pumpSettings(tester, repo);

    // 初始副标题显示当前版本。
    expect(find.text('当前版本 0.16.1'), findsOneWidget);

    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();

    // 弹层标题与列表副标题都是这句，弹层打开时共两处。
    expect(find.text('发现新版本 0.17.0'), findsNWidgets(2));
    expect(find.text('当前版本 0.16.1 → 0.17.0'), findsOneWidget);
    expect(find.text('Pomelo 0.17.0'), findsOneWidget);
    expect(find.text('修复播放队列偶发重复的问题'), findsOneWidget);
    // 测试宿主平台非移动/Windows，下载地址退回 Release 页面。
    expect(
      find.text('https://github.com/rangdl/pomelo/releases/tag/v0.17.0'),
      findsOneWidget,
    );
    expect(find.text('前往下载'), findsOneWidget);

    // 关闭弹层后弹层内容消失，列表副标题保留检查结果。
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(find.text('前往下载'), findsNothing);
    expect(find.text('发现新版本 0.17.0'), findsOneWidget);
  });

  testWidgets('检查失败时给出友好提示且不崩溃', (tester) async {
    final repo = _FakeUpdateRepository(
      () async => throw const UpdateCheckException('无法连接更新服务器，请检查网络后重试'),
    );
    await pumpSettings(tester, repo);

    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();

    expect(find.text('检查失败，点击重试'), findsOneWidget);
    expect(find.text('无法连接更新服务器，请检查网络后重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await dismissToast(tester);
  });

  testWidgets('「启动时自动检查更新」默认关闭，可开启并落盘', (tester) async {
    final repo = _FakeUpdateRepository(() async => _newerRelease());
    await pumpSettings(tester, repo);

    expect(find.text('启动时自动检查更新'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);

    await tester.tap(find.text('启动时自动检查更新'));
    await tester.pumpAndSettle();

    expect(find.text('开启'), findsOneWidget);
    expect(store.read<bool>(kAutoCheckUpdateKey), isTrue);
  });
}

# AGENTS.md

给在本仓库工作的 AI 智能体（Claude Code / Codex / Copilot / Cursor 等）的约定。
人也可以读，但不是给人类的入门文档——入门看 [README.md](README.md)，架构看
[ARCHITECTURE.md](ARCHITECTURE.md)。

## 项目速览

Pomelo（柚子音乐）是一个跨平台音乐播放器：Flutter 3.47.9 / Dart 3.13.7，
目标平台 Android / iOS / Windows。核心是可插拔音源插件——插件是 JS，跑在独立
Isolate 里的 QuickJS 引擎中，支持自有的 PM 格式以及 MusicFree、洛雪（LX）两种
第三方格式。

## 语言

- 所有面向用户的输出（回复、计划、总结、提交信息、UI 文案、代码注释）用**简体中文**。
- 技术术语、代码标识符、命令、文件路径保留英文原文。

## 提交信息

严格按 [.trae/rules/git-commit-message.md](.trae/rules/git-commit-message.md)：
中文，`<类型>(<范围>): <描述>`。

类型与范围**只在规则文件里定义**，不要在这里再列一份——两处各写一份正是之前
`chore` / `chore(release)` 被漏掉的原因。发版提交是 `chore(release): x.y.z+build`。

## 动手前先读

| 要碰的东西 | 先读 |
|---|---|
| 任何 UI / 布局 / 新页面 | [ARCHITECTURE.md](ARCHITECTURE.md) §2、[docs/responsive-ui-spec.md](docs/responsive-ui-spec.md)（响应式 v3.1：`DeviceTier` 管交互、`WidthBand` 管布局） |
| 分层、依赖方向、拆文件 | [ARCHITECTURE.md](ARCHITECTURE.md) §1.1、§6.4、§6.6 |
| **播放 / 取链 / open 相关（任何改动）** | [ARCHITECTURE.md](ARCHITECTURE.md) §6.5（播放流程的固定形态，**必读**） |
| 间距离散值、圆角、字号 | [UI_DESIGN.md](UI_DESIGN.md)、`lib/shared/ui/tokens.dart` |
| 插件运行时 / 插件格式 | [docs/plugin-format.md](docs/plugin-format.md)、[docs/compat/](docs/compat/) |
| 写测试 / 跑测试 | [docs/testing.md](docs/testing.md) |
| 曲目模型 / 多音源 / 本地媒体库 | [docs/local-library-plan.md](docs/local-library-plan.md) |
| 修 bug 之前 | [docs/pitfalls.md](docs/pitfalls.md)（已经踩过的坑，别踩第二次） |
| 挑活 / 排期 / 补功能 | [docs/optimization-backlog.md](docs/optimization-backlog.md)（按优先级排好的缺口清单） |

## 架构硬规则

这些是分层约束，破坏了会导致代码审查退回，不是风格偏好：

1. **响应式只有两套体系（见 `docs/responsive-ui-spec.md`）：`DeviceTier` 管交互、`WidthBand` 管布局。**
   页面层禁止自己写 `MediaQuery.size.width > 600` 之类的判断；新代码用
   `BandBuilder` / `context.band`（布局）与 `TierBuilder` / `context.tier`（交互）。
   迁移期旧 `WindowClassBuilder` / `context.windowClass` 仍可用，迁移完成后移除。
2. **布局决策只在壳层做。** 页面只管内容，不要判断"我是桌面所以左边留 rail"。
3. **插件 ↔ 宿主模型的转换只允许在 `lib/features/plugins/compat/` 完成。**
   UI、播放、存储不得读写 `Track.raw`，也不得感知 `platform` / `codec` 这类插件契约字段。
4. **弹层统一走自适应入口**：确认类用 `showAppModal` / `showAppConfirm`，单选列表用
   `showSelectionSheet`（都在 `lib/shared/widgets/`）。三者都按 `windowClass` 分支——
   移动端底部弹出、桌面端居中对话框。新增弹层照着它们的形态写，别直接裸调
   `showDialog` / `showModalBottomSheet`。
5. **弹层里的输入框不超过 3 个**。超过 3 个就不要再塞进弹层，改成独立子页面
   （底部弹层配上键盘，可用高度不够，输入框会被挤到屏幕外）。数量由数据或插件
   动态决定的表单，一律按子页面处理。
6. **状态用 Riverpod 3。** 没有 `StateProvider`，用 `NotifierProvider`。
7. **魔法数字进 tokens。** 新的间距/圆角/字号先加到 `lib/shared/ui/tokens.dart`。
8. **分层依赖方向**：`shared/` 不得 import `features/`；`domain/`、`data/` 不得
   import `presentation/`、`application/`；`plugins/runtime/` 不得 import
   `plugins/presentation/`。`shared/` 需要业务能力时用注入钩子（见
   `shared/media/media_contract.dart`），不要反向依赖。
9. **`shared/` 与壳层装配收敛在 `app/`。** 壳层（`adaptive_app_shell.dart`）只决定
   「放在哪」，首屏、播放胶囊这类业务组件由 `app/router.dart` 注入。
10. **页面滚动内容必须避开底部浮层。** 迷你播放胶囊与导航胶囊是**叠在内容之上**的，
    不占布局高度；页面自己不留白，最后一行就会被压住、滚不上来。统一用
    `pageBottomPadding(context, ref, hasNavigation: ...)`
    （`lib/shared/ui/page_bottom_inset.dart`）：一级页面传 `hasNavigation: true`，
    二级页面不传。**禁止再写死 `AppSpacing.floatingPlayerInset` / `AppSpacing.pagePadding`**
    ——写死值不随导航胶囊高度与安全区变化。弹层与内嵌组件不在此列。
    宽屏（tablet / desktop 且宽度档 md/lg）的导航在左侧侧栏，屏幕底部没有导航胶囊，
    `pageBottomPadding` 内部按窗口分级自动只算播放胶囊——页面**不要**自己
    判断断点去决定要不要传 `hasNavigation`。

11. **播放流程的形态是固定的，不要往里面加步骤。**
    点播放只做三步：`构造本地代理地址 → 交给 mpv → 结束`。
    取链、兜底、边播边存都在代理的 HTTP 请求里完成。
    - 不许在播放流程里 `await` 取链（`prefetchAudio` 只能 `unawaited`）；
    - 不许在 `open()` 之后加「确认加载」的等待、轮询或重开；
    - 判断「真的放出来了」只认**位置从 0 推进到非零**，不认 `open()` 返回
      或 `playing == true`（后两者在 mpv 根本没拉流时同样成立）。
    详见 [ARCHITECTURE.md](ARCHITECTURE.md) §6.5 与
    [docs/pitfalls.md](docs/pitfalls.md) §16。这条被改歪过两次，两次都
    上过真机才被发现。

以上第 3、6、8、10、11 条以及「页面层不得裸比 MediaQuery 尺寸」由
`test/architecture/layer_rules_test.dart` 在 CI 中检查。**新增分层规则先加测试**，
否则规则会在几次提交内失守。

## 常用命令

先 `source ./env.sh`（设置 `FLUTTER_HOME=/opt/flutter`、Android SDK；不设 Pub 镜像，
走官方源，避免 `pubspec.lock` 的包地址在镜像与官方之间来回漂移）。

```bash
flutter analyze          # 静态检查，提交前必跑
flutter test             # 单元测试
dart format lib test     # 提交前统一格式
flutter run -d windows   # 桌面跑起来看效果
```

测试需要 QuickJS 原生库，加载器会自动找 `packages/quickjs_engine/native/build/`
和 Flutter 桌面构建输出；本机 `flutter run`/`build` 成功过一次就能直接跑测试。
新机器接入、跨机器切换与分支流程见 [docs/workflow.md](docs/workflow.md)；
测试细节见 [docs/testing.md](docs/testing.md)。

## 目录约定

- `lib/` 按 `app/`（装配）、`shared/`（跨 feature）、`features/`（纵向切分）分层。
- `packages/` 放本地包与 vendored 依赖：`quickjs_engine`（含原生桥接源码）、
  `pomelo-plugin`（插件模板，**独立 git 仓库**，主仓库 `.gitignore` 已排除）、
  `audio_service_win`（Windows 媒体控制，MIT，vendored 自 0.1.0）。
- **vendored 包的本地改动必须打 `Pomelo:` 注释**，并在包内 README 记「改了什么、
  为什么、怎么升级上游」。升级时按 README 的清单重新应用改动。
- 曾经叫 `modules/`，已整体迁移到 `packages/`，看到旧路径就是过时文档。

## 发版

走 `.agents/skills/pomelo-release/SKILL.md`，别凭记忆操作。要点：

1. 对比上个 tag 以来的实际 diff 判定 patch / minor / major（不能只看 commit message）；
2. `tool/bump.sh <patch|minor|major>` 升版本（构建号自动 +1）；
3. 提交 + 打轻量 tag `vX.Y.Z` + 推 tag，触发三平台构建；
4. 等三平台全绿，核对 Release 三个资产齐全；
5. 核实巨魔源 `source-cn.json` 里版本列表真的更新了——**dispatch 失败只出 warning，
   CI 绿不代表源已刷新**。

## 给智能体的行为约束

- **不要自作主张修改与本任务无关的文件。** 发现别的问题先说出来，等确认。
- **不要用 `rm -rf` 清理目录。** 需要清构建产物时说明清楚删什么、为什么可删。
- **不要捏造验证结果。** 没跑过的测试就说没跑，没上真机就说没上；构建通过 ≠ 功能验证通过。
- **改动要能自证。** 声称修好了，附上命令输出或复现路径。
- 提交前看 `git status`：有不该提交的改动（临时文件、他人未完成的修改）就停下来问。

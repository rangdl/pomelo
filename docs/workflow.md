# 跨机器开发流程

> 适用场景：**单人、多台机器**（例如家里的 Windows 台式机、公司的 Mac、
> 一台 Linux 工作站）开发同一个仓库。只有你一个人类开发者，但每台机器上
> 都可能有一个 AI 助手（Claude Code / Codex 等）在工作。
>
> 核心目标：**任何一台机器换过去，都能在 5 分钟内回到可开发状态，
> 且不会因为环境差异产生假失败或意外提交。**

---

## 0. 一句话版本

**main 是唯一真相；分支只用于隔离未完成的活；每台机器的环境配置只写进
本机、不写进仓库；推分支不跑 CI，合并到 main 才跑。**

---

## 1. 分支模型

```
main ────●────●────●────●────▶   永远可构建、CI 绿、随时能发版
          \        /
           ●──●───●              feat/xxx：一台机器上的活，做完就合回
```

| 规则 | 说明 |
|---|---|
| `main` 只接受合并 | 不直接在 main 上改代码；唯一的例外是纯文档/CI 配置的小修（也要跑 CI） |
| 一个活一个分支 | 分支名 `feat/xxx`、`fix/xxx`、`chore/xxx`，命名即意图 |
| 分支生命周期短 | 做完立刻合回；超过一周的分支说明拆得不够小 |
| 合并方式 | 快进优先（`--ff-only`）；分叉了先 rebase |
| 合并后删分支 | 远端本地都删，避免分支列表变成考古现场 |

**为什么不用 gitflow / release 分支**：单人项目没有「并行发版」需求，
多一层分支只会多一层同步负担。tag 就是版本，main 就是最新。

---

## 2. 一台新机器接入（首次）

```bash
# 1) 克隆
git clone git@github.com:rangdl/pomelo.git
cd pomelo

# 2) 环境变量（每台机器路径不同，env.sh 已按本机固化）
source ./env.sh

# 3) 拉依赖
flutter pub get

# 4) 编译 QuickJS 原生库（测试与桌面运行都需要）
cmake -B packages/quickjs_engine/native/build \
      -S packages/quickjs_engine/native \
      -DCMAKE_BUILD_TYPE=Release
cmake --build packages/quickjs_engine/native/build -j

# 5) 自检（必须全绿再开始干活）
flutter analyze
flutter test            # 全部离线，不需要任何网络与外部脚本
```

> **第 4 步最容易漏。** 不编译原生库，`flutter test` 会有 30 个用例报
> 「测试环境缺少 QuickJS 原生库」，看起来像代码坏了，其实是环境没备好。
> `flutter run -d windows` 成功过一次的话，也能复用它产出的 DLL，但 CI 与
> Linux 上仍需要这一步。

### 每台机器的个性化配置

| 配置 | 放哪 | 是否进仓库 |
|---|---|---|
| Flutter / Android SDK 路径 | `env.sh` | ✅ 进仓库（各机器路径若不同，本地改后 **不要提交**，见 §5） |
| Pub / 引擎源 | 不设变量（默认官方） | ✅ 与 CI 一致 |
| Maven / Gradle 镜像 | `android/` 下构建脚本 | ✅ 进仓库 |
| IDE 配置、签名文件 | 本机 | ❌ 已被 .gitignore |

---

## 3. 日常开发循环

### 3.1 开工

```bash
git switch main
git pull --ff-only          # 永远先同步，避免在旧基线上开发
git switch -c fix/xxx       # 新分支
```

### 3.2 干活

```bash
# 改代码……
flutter analyze             # 每次改完都跑，别攒到最后
flutter test <相关测试>      # 快速反馈
dart format lib test        # 提交前统一格式
```

### 3.3 提交（小步、可回滚）

- 一个提交做一件事，能单独 revert。
- 提交信息按 `.trae/rules/git-commit-message.md`：`<类型>: <中文描述>`。
- **格式变更单独一个提交**（`style: 全仓应用 dart format`），不要和逻辑
  改动混在一起——否则 review 时看不出哪行是真改动。

### 3.4 合并到 main

```bash
git switch main
git pull --ff-only
git merge --ff-only fix/xxx     # 快进；如果报错说明分叉了，见下
git push origin main            # 触发 CI
```

**分叉了怎么办**（例如两台机器都从同一基线拉分支）：

```bash
git switch fix/xxx
git rebase main                 # 把自己的提交挪到最新 main 之后
git push --force-with-lease     # 只有自己的分支才能 force，且必须带 --force-with-lease
```

> `--force-with-lease` 会在远端有别人（或另一台机器上的你）的新提交时
> 拒绝推送，比 `--force` 安全。

### 3.5 合并后

```bash
git branch -d fix/xxx
git push origin --delete fix/xxx
```

---

## 4. 跨机器切换的注意事项

### 4.1 切走之前

```bash
git status                  # 工作区必须干净（或有意识地 stash）
git push origin <当前分支>   # 把分支推上去，另一台机器才能接着做
```

**不要用「U 盘拷代码」或「网盘同步整个目录」**——`.git` 与 `.dart_tool`
很容易被同步工具写坏，而且两边同时改会产生无法自动解决的冲突。

### 4.2 切过去之后

```bash
git fetch --all --prune
git switch <分支>
git pull --ff-only
flutter pub get             # pubspec.lock 变了就要跑
```

`pubspec.lock` 有变化时才需要 `pub get`；跨机器时建议无条件跑一次，成本几秒。

### 4.3 不同操作系统带来的差异

| 差异 | 应对 |
|---|---|
| 换行符（CRLF/LF） | 仓库应有 `.gitattributes` 统一为 LF；Windows 机器确认 `core.autocrlf=false` |
| 路径分隔符 | 代码里统一用 `Platform.pathSeparator` / `p.join`，不要硬编码 `/` |
| 原生库产物 | 各平台各编一份，产物已被 gitignore，不要提交 |
| 字体/资源 | 二进制资源进仓库，避免「我机器上能显示」 |

**自检**：切换机器后第一次 `flutter test` 全绿，才算环境就绪。

---

## 5. 本地改动的边界（很重要）

`env.sh` 进仓库，但它包含本机绝对路径。如果你在某台机器上改了它：

- **不要提交**这台机器的路径改动；
- 用 `git update-index --skip-worktree env.sh` 让 git 忽略本地修改；
- 或者提交时只 `git add` 具体的文件，不要 `git add -A`。

```bash
# 标记为「本地修改，不提交」
git update-index --skip-worktree env.sh

# 想同步仓库版本时，先解除标记
git update-index --no-skip-worktree env.sh
```

---

## 6. CI 的行为

两个 workflow 分工：

- **`analyze.yml`**：静态分析 + 格式检查 + 原生库编译 + 单元测试。
- **`releases.yml`**：先跑同样的校验（`verify` job），三平台构建都依赖它，
  校验过了才出包。

| 事件 | `analyze` | `releases` |
|---|---|---|
| push 到 `main` | ✅ 跑校验 | ❌ 不构建 |
| push 发版提交（`chore(release):`）到 `main` | ⏭️ 跳过 | ❌ |
| 开/更新 PR | ✅ 跑校验（合并前把关） | ❌ |
| push 到 `feat/**` 等开发分支 | ❌ 不跑，节省配额 | ❌ |
| 打 `v*` tag | ❌ | ✅ 先校验，再三平台构建 + 创建 Release + 通知巨魔源 |
| 手动触发 | ✅ | ✅ 全量构建 |

> **发版时不要两条流水线一起跑。** 发版流程固定为「先提交 `chore(release):`
> 并推到 main，再单独推 tag」：前者被 analyze 跳过（代码没变），后者由
> releases 自己校验一遍。这样同一份代码不会被并行校验两次。
>
> 两条流水线若真的并行跑了，也**不构成风险**：releases 的产物必须过 verify，
> 只是白白多花一次 Actions 时间。

> 两个 workflow 的 Linux 任务都用 `subosito/flutter-action` 的 `cache: true`，
> 缓存 key 含 `runner.os`，因此在同一系统下共用 Flutter SDK 缓存，不会各自
> 重新下载。

**单元测试**：全部离线——插件用例用 `test/fixtures/` 下的自写脚本，
HTTP 用例用 127.0.0.1 本地 mock。CI 直接 `flutter test`，没有排除列表，
也不依赖任何第三方真实音源脚本。详见 [testing.md](testing.md)。

---

## 7. 发版

走 `.agents/skills/pomelo-release/SKILL.md`，不要凭记忆。要点：

1. 对比上个 tag 的实际 diff 判定 patch / minor / major（不能只看 commit message）；
2. `tool/bump.sh <patch|minor|major>` 升版本（构建号 +1）；
3. 版本号**单独**提交为 `chore(release): x.y.z+build`，推到 main，等它结束；
4. 打轻量 tag `vX.Y.Z` 并推 tag（此时 releases 会先校验再构建）；
5. 等三平台全绿，核对 Release 三个资产齐全；
6. 核实巨魔源 `source-cn.json` 版本列表真的更新了。

---

## 8. 需要 AI 助手遵守的约定

每台机器上的助手都应该先读 `AGENTS.md`，额外补充：

1. **不要自作主张提交**：改完先报告，等确认后再 `git add/commit`。
2. **不要顺手格式化或整理无关文件**：会污染 diff，让跨机器的提交难以比对。
3. **不要在没跑过的情况下声称修好了**：附命令输出。
4. **不要在 main 上直接改**：先建分支。
5. **发现别的问题先报告**，不要顺手改掉。

---

## 9. 常见故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| 30 个测试报「缺少 QuickJS 原生库」 | 没编译原生库 | 按 §2 第 4 步编译 |
| `pubspec.lock` 出现大量 `url:` 改动 | 环境里设了镜像变量 | 确认 `env.sh` 未设 `PUB_HOSTED_URL`，`git checkout -- pubspec.lock` |
| 格式检查在 CI 红、本地绿 | 本地没跑 `dart format` | 提交前 `dart format lib test` |
| 合并报 `not possible to fast-forward` | 两台机器都从同一基线拉了分支 | `git rebase main` 后 `--force-with-lease` |
| Windows 上换行符乱 | `core.autocrlf` 设置不当 | `git config core.autocrlf false` |

---
name: pomelo-release
description: 给 Pomelo（柚子音乐）发版时使用：对比上个 tag 以来的全部改动判定版本号类型（patch/minor/major），用 tool/bump.sh 升版本，打 tag 触发三平台构建，并验证 Release 与 TrollStore 源。凡用户说"发版""发一版""release""出个新版本"都走这里。
---

# Pomelo 发版

固定流程，六步，不要跳步。发版不是「改个数字打个 tag」，版本号类型是**根据实际改动判断出来的**，判断错了 iOS/TrollStore 用户会装到语义错误的版本。

## 0. 前置检查

```bash
cd "$(git rev-parse --show-toplevel)"   # 仓库根目录
git fetch --all --tags --prune
git status -sb                 # 必须干净；有未提交改动先问用户
git log --oneline -1           # 确认在预期分支（当前工作分支，通常 feat/music-complete）
```

- 工作区脏 → 停下来问，别自动 stash 或提交。
- 有比 tag 更新的 `chore(release):` 提交 → 说明上个版本号已改过但没打 tag，需要问清是补打 tag 还是继续升。

## 1. 找出上个版本

```bash
LAST=$(git describe --tags --abbrev=0 --match 'v*')
echo "$LAST  $(git log -1 --format='%h %s' $LAST)"
git log --oneline "$LAST"..HEAD        # 上一版以来的提交
```

- 若 `$LAST` 不在当前分支 ancestry 里（`git merge-base --is-ancestor "$LAST" HEAD` 失败），说明上个 tag 在别的分支，**先问用户**，别猜。
- `$LAST..HEAD` 为空 → 没有可发的改动，直接告诉用户「自 $LAST 以来无提交，无需发版」并结束。

## 2. 判定版本类型（核心步骤，必须逐项核对）

逐个看 `$LAST..HEAD` 的每个提交**和它的实际 diff**，不能只看 commit message。
先看总览，再定点看关键文件。特别注意：提交里出现「新增设置项 / 新开关」时，
先确认它的**默认值**——默认关＝对老用户无感＝patch。

```bash
git diff --stat "$LAST"..HEAD | tail -30
git log "$LAST"..HEAD --format='%s' 
git diff "$LAST"..HEAD -- pubspec.yaml      # 确认上个版本号
git diff "$LAST"..HEAD -- lib/ packages/ | head -200
```

按下面的规则定类型。**先问一个问题：已有用户什么都不改，升级后感知得到变化吗？**
感知不到 → patch。感知得到 → 再按表格往下判。

| 类型 | 触发条件（满足任一） |
|---|---|
| **major** | 用户数据/配置不兼容：存储 schema 破坏性变更、插件格式不兼容旧插件、备份恢复格式不兼容、需要用户手动迁移任何东西。提交里出现 `BREAKING CHANGE`、`不兼容`、`破坏性`。 |
| **minor** | **默认生效**的新功能：升级后用户直接看到新页面、新入口、新能力（如新增 WebDAV 备份、新增插件格式 v1 且旧插件仍可用）。新增依赖或新平台支持也算。 |
| **patch** | 修复、性能、重构、内部整理、文案、测试、CI/脚本、文档；以及**默认关闭、需要用户主动开启**的设置项——用户不打开就和旧版一样。 |

边界判定：
- **默认关闭的可选开关**（如「允许凭证上传」默认关）：patch。默认值是「关」就意味着已有用户的行为不变。
- **默认开启的新开关 / 改变默认值**：minor，因为老用户升级后行为会变。
- **renovate/依赖升级**：patch，除非主版本号跳跃且改动调用点。
- **纯重构/迁移**（如 `modules/` → `packages/`）：patch，前提是行为不变。
- **新插件格式落地但兼容旧格式**：minor，不是 major。
- 拿不准时按上面的「感知得到变化吗」定性，并在回复里**说明理由**，让用户有机会否决。不要为了保险把 patch 抬成 minor——虚高的版本号会让用户以为有大功能，破坏性变更本身已由 major 一档兜住。

结论要写清楚：`patch → 0.1.21+22`，附一句话理由（引用了哪几个提交）。

## 3. 升版本号

本仓库没有 `bump` 全局命令，用项目内置脚本：

```bash
tool/bump.sh patch      # 或 minor / major
```

脚本输出新版本到 stdout、`旧 -> 新` 到 stderr。规则：

- 构建号（`+` 后面）**每次发版都 +1**，脚本自动处理。
- 别手改 `pubspec.yaml`。
- `packages/quickjs_engine` 有独立版本号，**不跟着升**（它是本地 path 依赖，跟主包版本无关）。

## 4. 提交并打 tag

```bash
NEXT=$(grep -E '^version:' pubspec.yaml | sed -E 's/^version:[[:space:]]*//' | cut -d+ -f1)
git add pubspec.yaml
git commit -m "chore(release): ${NEXT}+$(grep -E '^version:' pubspec.yaml | sed -E 's/.*\+//')"
git tag "v${NEXT}"                       # 轻量标签，与本仓库历史一致，别用 -a
git push origin HEAD
git push origin "v${NEXT}"
```

- commit message 必须是中文、格式 `chore(release): x.y.z+build`（仓库 `.trae/rules/git-commit-message.md` 要求）。
- **版本号必须单独成一个 `chore(release):` 提交，不要混进别的提交。** `analyze.yml`
  靠这个前缀识别发版提交并在 main 上跳过——混进 `docs:` / `test:` 之类的提交里，
  推 main 时就会和 tag 的 releases 并行校验同一份代码。只 `git add pubspec.yaml`。
- 先推 main 的提交，**等它结束**（或被跳过），再推 tag。
- 提交信息末尾按当前会话的 attribution 要求加 `Co-Authored-By:` 行。
- tag 是**轻量 tag**（`git cat-file -t` 应为 `commit`），历史全是这样。
- 推 tag 触发 releases：它先跑 verify（analyze + format + 测试），过了才三平台构建。
  推 main 只跑 analyze，且发版提交会被跳过。

## 5. 等构建并验证

```bash
gh run list --workflow=releases.yml --limit 3
gh run watch <run-id> --exit-status        # 三平台约 6-10 分钟
gh release view "v${NEXT}" --json name,assets --jq '{name, assets: [.assets[].name]}'
```

必须全部满足：
- android / ios / windows 三个 job **全绿**（任一红 → 把失败日志贴给用户，不要宣布发版成功）。
- Publish Release job 绿。
- Release 资产齐全：`pomelo-android.apk`、`pomelo-ios-unsigned.ipa`、`pomelo-windows.zip`。

构建失败时按日志定位；常见坑：
- `GeneratedPluginRegistrant.java` 被本地跑测试污染，多注册了 `integration_test` → 编辑该文件删掉那几行（`rm` 会被安全策略拦）。
- Gradle 缓存在某次改动 `build.gradle` 后会 miss，属正常，看日志 `Cache not found` 还是 `Cache restored`。
- iOS 产物是未签名 IPA，属预期。

## 6. 巨魔源

```bash
gh run list -R rangdl/trollstore-source --limit 3
```

- `TROLLSTORE_DISPATCH_TOKEN` **已配置**时，Publish Release 会自动 dispatch，这里应看到一次 `app-release` 触发的运行，确认它绿。
- 未配置时（日志出现「未配置 TROLLSTORE_DISPATCH_TOKEN，跳过巨魔源刷新」）→ 手动触发：
  ```bash
  gh workflow run refresh.yml -R rangdl/trollstore-source
  ```
  等它跑完，再核对 `source-cn.json` 里该 app 的版本列表包含新版本：
  ```bash
  gh api repos/rangdl/trollstore-source/contents/source-cn.json --jq '.content' | base64 -d | grep -A5 柚子音乐
  ```
- dispatch 触发失败只会出 `::warning::`，不会让 job 变红——所以**不能只看 CI 绿就认为源已刷新**，必须上面这步验证。

## 7. 汇报

给用户的内容，简洁但必须包含：

1. 版本号与判定理由（patch/minor/major 是什么、依据哪几个提交）。
2. Release 链接。
3. 三个平台的构建耗时（跟上一版对比，能看出缓存是否生效）。
4. 巨魔源状态：自动刷新成功 / 手动触发 / 未刷新（并说明原因）。
5. **如实说明未验证的部分**：新功能是否只在 CI 跑过、有没有真机验证。不要把「构建通过」说成「功能验证通过」。

## 禁止事项

- 不要在构建失败时手动上传或修改 Release 资产来「凑绿」。
- 不要跳过版本类型判定直接 `tool/bump.sh patch`——除非用户明确说「就打个 patch」。
- 不要强推 tag（`git push -f origin v*`），版本号发错了宁可升下一个号。
- 不要在 `main` 分支上直接发版，除非用户明确要求合并。

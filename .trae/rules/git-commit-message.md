---
alwaysApply: true
scene: git_message
---

- 所有 git commit message **必须**使用简体中文
- 严格使用格式：`<类型>(<范围>): <描述>`，范围可省略，省略时写作 `<类型>: <描述>`
- 允许类型：
  - `feat`（新功能）
  - `fix`（修复）
  - `docs`（文档）
  - `refactor`（重构，行为不变）
  - `test`（测试）
  - `chore`（构建、依赖、CI、发版等杂项）
- 范围用小写英文，指明改动落在哪一块，如 `feat(plugins):`、`fix(playback):`、`fix(ci):`；跨模块或无法归类时省略
- 发版提交固定写 `chore(release): x.y.z+build`，且只包含 `pubspec.yaml` 的版本号改动
- 只输出最终 commit message，不要附加解释
- 描述要短、准、清晰
